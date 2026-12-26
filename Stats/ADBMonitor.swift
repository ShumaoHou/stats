import Foundation

public final class ADBMonitor: @unchecked Sendable {
    public static let refreshInterval: TimeInterval = 2
    public static let commandTimeout: TimeInterval = 5

    private let queue = DispatchQueue(label: "com.stats.ADBMonitor")
    private let runner: ADBCommandRunner
    private let executable: String?
    private let historyStore: ADBDeviceHistoryStore
    private let refreshInterval: TimeInterval
    private let timeout: TimeInterval
    private var stateChange: ((ADBMonitorState) -> Void)?
    private var timer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var refreshID: UUID?
    private var modelTasks: [String: UUID] = [:]
    private var resolvedSerials = Set<String>()
    private var snapshot: ADBMonitorState

    public init(
        executable: String?,
        refreshInterval: TimeInterval = ADBMonitor.refreshInterval,
        timeout: TimeInterval = ADBMonitor.commandTimeout,
        historyStore: ADBDeviceHistoryStore = ADBDeviceHistoryStore()
    ) {
        self.executable = executable
        self.refreshInterval = refreshInterval
        self.timeout = timeout
        self.historyStore = historyStore
        self.runner = ADBCommandRunner(queue: queue)
        self.snapshot = ADBMonitorState(
            isRunning: false,
            devices: [],
            error: executable == nil ? .executableNotFound : nil,
            history: historyStore.devices
        )
    }

    public convenience init(refreshInterval: TimeInterval = ADBMonitor.refreshInterval,
                            timeout: TimeInterval = ADBMonitor.commandTimeout) {
        self.init(executable: ADBEnvironment().locate(), refreshInterval: refreshInterval, timeout: timeout)
    }

    public convenience init() {
        self.init(refreshInterval: ADBMonitor.refreshInterval, timeout: ADBMonitor.commandTimeout)
    }

    public var state: ADBMonitorState { queue.sync { snapshot } }

    // May be set from any thread; invoked only on the main thread.
    public var onChange: ((ADBMonitorState) -> Void)? {
        get { queue.sync { stateChange } }
        set { queue.sync { stateChange = newValue } }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self = self, !self.snapshot.isRunning else { return }
            self.snapshot = ADBMonitorState(isRunning: true, devices: self.snapshot.devices, error: self.snapshot.error, history: self.snapshot.history)
            self.publish()
            self.refresh()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.refreshInterval, repeating: self.refreshInterval)
            timer.setEventHandler { [weak self] in self?.refresh() }
            self.timer = timer
            timer.resume()
        }
    }

    public func stop() {
        queue.sync {
            guard self.snapshot.isRunning else { return }
            self.generation &+= 1
            self.snapshot = ADBMonitorState(isRunning: false, devices: self.snapshot.devices, error: self.snapshot.error, history: self.snapshot.history)
            self.timer?.cancel()
            self.timer = nil
            self.runner.cancelAll()
            self.refreshID = nil
            self.modelTasks.removeAll()
            self.resolvedSerials.removeAll()
            self.publish()
        }
    }

    public func refresh() {
        queue.async { [weak self] in
            guard let self = self, self.snapshot.isRunning, self.refreshID == nil else { return }
            guard let executable = self.executable else {
                self.setError(.executableNotFound)
                return
            }
            let generation = self.generation
            let id = UUID()
            self.refreshID = id
            self.runner.run(id: id, executable: executable, arguments: ["devices", "-l"], timeout: self.timeout) { [weak self] result in
                guard let self = self, self.snapshot.isRunning, generation == self.generation else { return }
                self.refreshID = nil
                switch result {
                case .success(let output):
                    self.setError(nil)
                    self.apply(ADBDeviceParser.parse(output))
                case .failure(let error):
                    self.setError(error as? ADBClientError ?? .commandFailed)
                }
            }
        }
    }

    private func apply(_ parsed: [ADBDevice]) {
        let previous = Dictionary(uniqueKeysWithValues: snapshot.devices.map { ($0.serial, $0) })
        let online = Set(parsed.filter(\.isOnline).map(\.serial))
        resolvedSerials.formIntersection(online)
        for serial in modelTasks.keys where !online.contains(serial) {
            if let id = modelTasks.removeValue(forKey: serial) { runner.cancel(id) }
        }

        let merged = parsed.map { device -> ADBDevice in
            guard device.isOnline, let old = previous[device.serial], old.isOnline else { return device }
            return device.resolving(old.resolvedModel)
        }
        let changed = merged != snapshot.devices
        let historyChanged = historyStore.reconcile(with: parsed)
        snapshot = ADBMonitorState(isRunning: true, devices: merged, error: snapshot.error, history: historyStore.devices)
        if changed || historyChanged { publish() }
        for device in merged where device.isOnline && !resolvedSerials.contains(device.serial) && modelTasks[device.serial] == nil {
            resolveModel(device)
        }
    }

    private func resolveModel(_ device: ADBDevice) {
        guard let executable = executable else { return }
        let serial = device.serial
        let generation = self.generation
        let id = UUID()
        modelTasks[serial] = id
        queue.async { [weak self] in
            guard let self = self, self.snapshot.isRunning, generation == self.generation,
                  self.modelTasks[serial] == id else { return }
            self.runner.run(id: id, executable: executable, arguments: ["-s", serial, "shell", "getprop", "ro.product.model"], timeout: self.timeout) { [weak self] result in
                guard let self = self, self.snapshot.isRunning, generation == self.generation else { return }
                self.modelTasks[serial] = nil
                if case .failure(ADBClientError.cancelled) = result { return }
                guard let index = self.snapshot.devices.firstIndex(where: { $0.serial == serial && $0.isOnline }) else { return }
                self.resolvedSerials.insert(serial)
                if case .success(let output) = result {
                    let model = output.split(whereSeparator: \.isNewline).first.map(String.init)
                    let updated = self.snapshot.devices[index].resolving(model)
                    self.snapshot = ADBMonitorState(isRunning: true, devices: self.snapshot.devices.replacing(at: index, with: updated), error: self.snapshot.error, history: self.snapshot.history)
                    self.publish()
                }
            }
        }
    }

    private func setError(_ error: ADBClientError?) {
        guard snapshot.error != error else { return }
        snapshot = ADBMonitorState(isRunning: snapshot.isRunning, devices: snapshot.devices, error: error, history: snapshot.history)
        publish()
    }

    // The state is captured on the serial queue; delivery is always on the main thread.
    private func publish() {
        let state = snapshot
        let generation = self.generation
        DispatchQueue.main.async { [weak self] in
            let callback: ((ADBMonitorState) -> Void)? = self?.queue.sync {
                guard let self = self, generation == self.generation, self.snapshot == state else { return nil }
                return self.stateChange
            }
            callback?(state)
        }
    }
}

private extension Array {
    func replacing(at index: Index, with element: Element) -> [Element] {
        var copy = self
        copy[index] = element
        return copy
    }
}
