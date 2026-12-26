import Foundation

public struct ADBConnectionRecord: Codable, Equatable, Identifiable {
    public let id: UUID
    public let connectedAt: Date
    public var disconnectedAt: Date?

    public var isActive: Bool { self.disconnectedAt == nil }

    public init(id: UUID = UUID(), connectedAt: Date, disconnectedAt: Date? = nil) {
        self.id = id
        self.connectedAt = connectedAt
        self.disconnectedAt = disconnectedAt
    }
}

public struct ADBDeviceHistory: Codable, Equatable, Identifiable {
    public let serial: String
    public var model: String?
    public let firstSeenAt: Date
    public var lastActivityAt: Date
    public var records: [ADBConnectionRecord]

    public var isConnected: Bool { self.records.contains { $0.isActive } }
    public var activeRecord: ADBConnectionRecord? { self.records.first { $0.isActive } }
    public var id: String { self.serial }

    public init(serial: String, model: String? = nil, firstSeenAt: Date,
                lastActivityAt: Date, records: [ADBConnectionRecord]) {
        self.serial = serial
        self.model = model
        self.firstSeenAt = firstSeenAt
        self.lastActivityAt = lastActivityAt
        self.records = records
    }
}

public final class ADBDeviceHistoryStore {
    public static let shared = ADBDeviceHistoryStore(defaults: .standard)

    private let defaults: UserDefaults?
    private let now: () -> Date
    private let key = "adb_device_history_v1"
    private var suppressedSerials: Set<String> = []
    public private(set) var devices: [ADBDeviceHistory] = []

    public init(defaults: UserDefaults? = nil, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        self.load()
    }

    public func history(for serial: String) -> ADBDeviceHistory? {
        self.devices.first { $0.serial == serial }
    }

    @discardableResult
    public func reconcile(with devices: [ADBDevice]) -> Bool {
        let now = self.now()
        var updated = self.devices
        let current = Dictionary(uniqueKeysWithValues: devices.map { ($0.serial, $0) })
        let currentSerials = Set(current.keys)
        let previousSuppressed = self.suppressedSerials
        self.suppressedSerials.formIntersection(currentSerials)

        for index in updated.indices {
            guard current[updated[index].serial] == nil,
                  let recordIndex = updated[index].records.firstIndex(where: { $0.isActive }) else { continue }
            updated[index].records[recordIndex].disconnectedAt = now
            updated[index].lastActivityAt = now
        }

        for device in devices {
            guard !self.suppressedSerials.contains(device.serial) else { continue }
            guard let index = updated.firstIndex(where: { $0.serial == device.serial }) else {
                let record = ADBConnectionRecord(connectedAt: now)
                updated.append(ADBDeviceHistory(
                    serial: device.serial,
                    model: device.model,
                    firstSeenAt: now,
                    lastActivityAt: now,
                    records: [record]
                ))
                continue
            }

            if let model = device.model, updated[index].model != model {
                updated[index].model = model
            }
            if updated[index].activeRecord == nil {
                updated[index].records.insert(ADBConnectionRecord(connectedAt: now), at: 0)
                updated[index].lastActivityAt = now
            }
            if updated[index].records.count > 10 {
                updated[index].records.removeLast(updated[index].records.count - 10)
            }
        }

        updated.sort { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected }
            if lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt > rhs.lastActivityAt }
            return lhs.serial < rhs.serial
        }
        if updated.count > 10 {
            for removed in updated.suffix(updated.count - 10) where currentSerials.contains(removed.serial) {
                self.suppressedSerials.insert(removed.serial)
            }
            updated.removeLast(updated.count - 10)
        }

        let devicesChanged = updated != self.devices
        if devicesChanged { self.devices = updated }
        if devicesChanged || self.suppressedSerials != previousSuppressed { self.save() }
        return devicesChanged
    }

    private func load() {
        guard let data = self.defaults?.data(forKey: self.key) else { return }
        if let stored = try? JSONDecoder().decode(StoredHistory.self, from: data) {
            self.devices = Array(stored.devices.prefix(10))
            self.suppressedSerials = Set(stored.suppressedSerials)
            return
        }
        if let decoded = try? JSONDecoder().decode([ADBDeviceHistory].self, from: data) {
            self.devices = Array(decoded.prefix(10))
        }
    }

    private func save() {
        guard let defaults = self.defaults else { return }
        let stored = StoredHistory(devices: self.devices, suppressedSerials: Array(self.suppressedSerials).sorted())
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: self.key)
    }

    private struct StoredHistory: Codable {
        var devices: [ADBDeviceHistory]
        var suppressedSerials: [String]
    }
}
