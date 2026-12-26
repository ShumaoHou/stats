import Foundation

public enum ADBClientError: Error, Equatable {
    case executableNotFound
    case commandFailed
    case timedOut
    case cancelled
}

public struct ADBDevice: Equatable, Hashable, Identifiable {
    public enum State: Equatable, Hashable {
        case online
        case offline
        case unauthorized
        case other(String)

        public var rawValue: String {
            switch self {
            case .online: return "device"
            case .offline: return "offline"
            case .unauthorized: return "unauthorized"
            case .other(let value): return value
            }
        }
    }

    public let serial: String
    public let state: State
    public let fallbackModel: String?
    public private(set) var resolvedModel: String?

    public var id: String { serial }
    public var isOnline: Bool { state == .online }
    // nil lets the UI provide its localized fallback.
    public var model: String? {
        let resolved = resolvedModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let resolved = resolved, !resolved.isEmpty { return resolved }
        let fallback = fallbackModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback?.isEmpty == false ? fallback : nil
    }

    func resolving(_ model: String?) -> ADBDevice {
        var copy = self
        copy.resolvedModel = model
        return copy
    }
}

public enum ADBDeviceParser {
    public static func parse(_ output: String) -> [ADBDevice] {
        let lines = output.split(whereSeparator: \.isNewline)
        let header = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == "List of devices attached" }
        var devices: [String: ADBDevice] = [:]

        for rawLine in lines.dropFirst(header.map { $0 + 1 } ?? 0) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, !String(parts[0]).hasSuffix(":") else { continue }
            let stateText = parts.count >= 3 && parts[1] == "no" && parts[2] == "permissions" ? "no permissions" : String(parts[1])
            guard let state = ADBDevice.State(rawValue: stateText) else { continue }
            let details = parts.dropFirst(stateText == "no permissions" ? 3 : 2)
            let fallback = details.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) }
            let device = ADBDevice(serial: String(parts[0]), state: state, fallbackModel: fallback, resolvedModel: nil)
            if let existing = devices[device.serial] {
                if existing.state != state {
                    if device.isOnline { devices[device.serial] = device }
                } else if existing.model == nil, device.model != nil {
                    devices[device.serial] = device
                }
            } else {
                devices[device.serial] = device
            }
        }
        return devices.values.sorted { $0.serial < $1.serial }
    }
}

private extension ADBDevice.State {
    init?(rawValue: String) {
        switch rawValue {
        case "device": self = .online
        case "offline": self = .offline
        case "unauthorized": self = .unauthorized
        case "recovery", "sideload", "bootloader", "host", "connecting", "authorizing", "rescue", "no permissions":
            self = .other(rawValue)
        default: return nil
        }
    }
}

struct ADBEnvironment {
    private let explicitPath: String?
    private let path: String?
    private let homeDirectory: String?
    private let standardPaths: [String]

    init(
        explicitPath: String? = ProcessInfo.processInfo.environment["ADB_PATH"],
        path: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDirectory: String? = NSHomeDirectory(),
        standardPaths: [String] = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
    ) {
        self.explicitPath = explicitPath
        self.path = path
        self.homeDirectory = homeDirectory
        self.standardPaths = standardPaths
    }

    func locate() -> String? {
        let pathCandidates = (path ?? "").split(separator: ":").map { "\($0)/adb" }
        let homeCandidate = homeDirectory.map { [$0 + "/Library/Android/sdk/platform-tools/adb"] } ?? []
        let candidates = (explicitPath.map { [$0] } ?? []) + pathCandidates + standardPaths + homeCandidate
        return candidates.first { isExecutable($0) }
    }

    private func isExecutable(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }
}

public struct ADBMonitorState: Equatable {
    public let isRunning: Bool
    public let devices: [ADBDevice]
    public let error: ADBClientError?
    public let history: [ADBDeviceHistory]

    public var onlineCount: Int { devices.filter(\.isOnline).count }

    public init(isRunning: Bool, devices: [ADBDevice], error: ADBClientError?, history: [ADBDeviceHistory] = []) {
        self.isRunning = isRunning
        self.devices = devices
        self.error = error
        self.history = history
    }
}

// Call on the serial queue; cancellation is synchronous and iteration-safe.
final class ADBCommandRunner {
    private let queue: DispatchQueue
    private var active: [UUID: CommandExecution] = [:]

    init(queue: DispatchQueue) { self.queue = queue }

    func run(id: UUID = UUID(), executable: String, arguments: [String], timeout: TimeInterval,
             completion: @escaping (Result<String, Error>) -> Void) {
        let execution = CommandExecution(
            executable: executable, arguments: arguments, timeout: timeout, queue: queue,
            completion: { [weak self] result in
                self?.active[id] = nil
                completion(result)
            })
        active[id] = execution
        execution.start()
    }

    func cancel(_ id: UUID) { active[id]?.cancel() }

    func cancelAll() {
        let executions = Array(active.values)
        executions.forEach { $0.cancel() }
    }
}

private final class CommandExecution: @unchecked Sendable {
    private let executable: String
    private let arguments: [String]
    private let queue: DispatchQueue
    private let completion: (Result<String, Error>) -> Void
    private let process = Process()
    private let output = Pipe()
    private var readSource: DispatchSourceRead?
    private var timeoutSource: DispatchSourceTimer?
    private var data = Data()
    private var finished = false
    private var exited = false
    private var outputFinished = false
    private var status: Int32 = 0
    private let timeout: TimeInterval

    init(executable: String, arguments: [String], timeout: TimeInterval,
         queue: DispatchQueue, completion: @escaping (Result<String, Error>) -> Void) {
        self.executable = executable
        self.arguments = arguments
        self.timeout = timeout
        self.queue = queue
        self.completion = completion
    }

    func start() {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] terminated in
            guard let self = self else { return }
            self.queue.async {
                guard !self.finished else { return }
                self.exited = true
                self.status = terminated.terminationStatus
                self.finishIfReady()
            }
        }

        let reader = output.fileHandleForReading
        let source = DispatchSource.makeReadSource(fileDescriptor: reader.fileDescriptor, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self = self, !self.finished else { return }
            let chunk = reader.availableData
            if chunk.isEmpty {
                self.outputFinished = true
                source.cancel()
                self.finishIfReady()
            } else {
                self.data.append(chunk)
            }
        }
        readSource = source
        source.setCancelHandler { try? reader.close() }
        source.resume()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + max(0, timeout))
        timer.setEventHandler { [weak self] in self?.finish(.failure(ADBClientError.timedOut), terminate: true) }
        timeoutSource = timer
        timer.resume()

        do {
            try process.run()
        } catch {
            finish(.failure(ADBClientError.commandFailed))
        }
    }

    func cancel() { finish(.failure(ADBClientError.cancelled), terminate: true) }

    private func finishIfReady() {
        guard exited, outputFinished else { return }
        if status == 0 {
            finish(.success(String(decoding: data, as: UTF8.self)))
        } else {
            finish(.failure(ADBClientError.commandFailed))
        }
    }

    private func finish(_ result: Result<String, Error>, terminate: Bool = false) {
        guard !finished else { return }
        finished = true
        timeoutSource?.cancel()
        timeoutSource = nil
        readSource?.cancel()
        readSource = nil
        process.terminationHandler = nil
        if terminate && process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        try? output.fileHandleForWriting.close()
        completion(result)
    }
}
