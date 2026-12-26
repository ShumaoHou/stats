import Foundation

struct ADBHistoryTests {
    private static var failures = 0
    private static var checks = 0

    static func run() -> Bool {
        testConnectDisconnectAndReconnect()
        testSortingAndModelUpdate()
        testDeviceAndRecordLimits()
        testPersistenceAndRestartRecovery()
        testSuppressionPersistsAcrossRestart()
        print("ADBHistory: \(checks - failures)/\(checks) checks passed")
        return failures == 0
    }

    private static func testConnectDisconnectAndReconnect() {
        var now = Date(timeIntervalSince1970: 1_000)
        let store = ADBDeviceHistoryStore(now: { now })
        let device = ADBDevice(serial: "A", state: .online, fallbackModel: "Pixel", resolvedModel: nil)
        check(store.reconcile(with: [device]), "First successful snapshot must record a connection")
        check(store.devices.count == 1 && store.devices.first?.isConnected == true, "Device must be marked connected")
        check(store.devices.first?.records.count == 1 && store.devices.first?.activeRecord?.connectedAt == now,
              "Connection record must capture the connection time")
        check(!store.reconcile(with: [device]), "Repeated snapshots must not duplicate a connection")

        now = now.addingTimeInterval(10)
        check(store.reconcile(with: []), "Disappearance must close the active record")
        check(!(store.devices.first?.isConnected ?? true) && store.devices.first?.records.first?.disconnectedAt == now,
              "Leave time must be stored on the same connection record")

        now = now.addingTimeInterval(10)
        check(store.reconcile(with: [device]), "Reappearance must create a new connection record")
        check(store.devices.first?.records.count == 2 && store.devices.first?.records.first?.isActive == true,
              "Newest connection must be active and first in the list")
        check(store.devices.first?.records.dropFirst().first?.disconnectedAt != nil, "Older connection must remain closed")
    }

    private static func testSortingAndModelUpdate() {
        var now = Date(timeIntervalSince1970: 2_000)
        let store = ADBDeviceHistoryStore(now: { now })
        let a = ADBDevice(serial: "A", state: .online, fallbackModel: "Alpha", resolvedModel: nil)
        let b = ADBDevice(serial: "B", state: .offline, fallbackModel: "Beta", resolvedModel: nil)
        store.reconcile(with: [a])
        now = now.addingTimeInterval(10)
        store.reconcile(with: [a, b])
        check(store.devices.map(\.serial) == ["B", "A"], "Newer connection must sort above older connection")

        now = now.addingTimeInterval(10)
        store.reconcile(with: [a])
        check(store.devices.map(\.serial) == ["A", "B"], "Currently connected devices must sort above disconnected history")
        check(store.history(for: "B")?.records.first?.disconnectedAt == now, "Departure must update recent activity")

        now = now.addingTimeInterval(10)
        let resolved = a.resolving("Pixel Pro")
        store.reconcile(with: [resolved])
        check(store.history(for: "A")?.model == "Pixel Pro", "Resolved model must update the historical device")
    }

    private static func testDeviceAndRecordLimits() {
        var now = Date(timeIntervalSince1970: 3_000)
        let store = ADBDeviceHistoryStore(now: { now })
        for index in 1...11 {
            now = now.addingTimeInterval(1)
            let device = ADBDevice(serial: "S\(index)", state: .online, fallbackModel: nil, resolvedModel: nil)
            store.reconcile(with: store.devices.compactMap { history in
                ADBDevice(serial: history.serial, state: history.isConnected ? .online : .offline,
                          fallbackModel: history.model, resolvedModel: nil)
            } + [device])
        }
        check(store.devices.count == 10, "History must keep at most ten devices")
        check(store.devices.first?.serial == "S11" && store.devices.last?.serial == "S2",
              "Eleventh device must evict the oldest record and sort newest first")
        check(store.history(for: "S1") == nil, "Evicted device must no longer be stored")
        let allCurrent = (1...11).map { ADBDevice(serial: "S\($0)", state: .online, fallbackModel: nil, resolvedModel: nil) }
        let stableSnapshot = store.devices
        check(!store.reconcile(with: allCurrent) && store.devices == stableSnapshot,
              "An evicted but still connected device must not churn the ten-device history")
        store.reconcile(with: allCurrent.filter { $0.serial != "S1" })
        store.reconcile(with: allCurrent)
        check(store.history(for: "S1")?.isConnected == true && store.history(for: "S2") == nil,
              "An evicted device can return after it leaves and reconnects")

        var repeatNow = Date(timeIntervalSince1970: 4_000)
        let repeated = ADBDeviceHistoryStore(now: { repeatNow })
        let device = ADBDevice(serial: "REPEAT", state: .online, fallbackModel: nil, resolvedModel: nil)
        for _ in 0..<11 {
            repeated.reconcile(with: [device])
            repeatNow = repeatNow.addingTimeInterval(1)
            repeated.reconcile(with: [])
            repeatNow = repeatNow.addingTimeInterval(1)
        }
        check(repeated.devices.first?.records.count == 10, "Each device must keep at most ten connection records")
        check(repeated.devices.first?.records.first?.isActive == false, "Latest completed cycle must remain closed")
    }

    private static func testPersistenceAndRestartRecovery() {
        let suite = "eu.exelban.Stats.ADBHistoryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var now = Date(timeIntervalSince1970: 5_000)
        let store = ADBDeviceHistoryStore(defaults: defaults, now: { now })
        let device = ADBDevice(serial: "PERSIST", state: .online, fallbackModel: "Pixel", resolvedModel: nil)
        store.reconcile(with: [device])

        now = now.addingTimeInterval(30)
        let restarted = ADBDeviceHistoryStore(defaults: defaults, now: { now })
        check(restarted.devices.count == 1 && restarted.devices[0].isConnected,
              "History and open connection must survive an app restart")
        restarted.reconcile(with: [])
        check(!(restarted.devices.first?.isConnected ?? true) && restarted.devices.first?.records.first?.disconnectedAt == now,
              "First successful snapshot after restart must close a device that is no longer present")
    }

    private static func testSuppressionPersistsAcrossRestart() {
        let suite = "eu.exelban.Stats.ADBHistoryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var now = Date(timeIntervalSince1970: 6_000)
        let store = ADBDeviceHistoryStore(defaults: defaults, now: { now })
        let all = (1...11).map { ADBDevice(serial: "P\($0)", state: .online, fallbackModel: nil, resolvedModel: nil) }
        for device in all {
            now = now.addingTimeInterval(1)
            let previous = store.devices.compactMap { history in
                ADBDevice(serial: history.serial, state: history.isConnected ? .online : .offline,
                          fallbackModel: history.model, resolvedModel: nil)
            }
            store.reconcile(with: previous + [device])
        }
        let snapshot = store.devices
        let restarted = ADBDeviceHistoryStore(defaults: defaults, now: { now })
        check(!restarted.reconcile(with: all) && restarted.devices == snapshot,
              "Suppressed evicted devices must stay suppressed after restart")
    }

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }
}
