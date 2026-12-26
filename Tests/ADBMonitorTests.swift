import Foundation

private var failures = 0
private var checks = 0
private let stateWaitTimeout: TimeInterval = 10

private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    checks += 1
    if condition() {
        print("PASS \(name)")
    } else {
        failures += 1
        print("FAIL \(name)")
    }
}

private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
}

private func refreshUntil(_ monitor: ADBMonitor, timeout: TimeInterval = stateWaitTimeout,
                         _ condition: @escaping () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        monitor.refresh()
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        if condition() { return true }
    } while Date() < deadline
    return condition()
}

private final class TestADB {
    let directory: URL
    let executable: URL
    let modeURL: URL
    let devicesURL: URL
    let modelsURL: URL
    let delayURL: URL
    let modelDelayURL: URL
    let callsURL: URL
    let pidURL: URL
    let modelDoneURL: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ADBMonitorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        executable = directory.appendingPathComponent("adb")
        modeURL = directory.appendingPathComponent("mode")
        devicesURL = directory.appendingPathComponent("devices")
        modelsURL = directory.appendingPathComponent("models")
        delayURL = directory.appendingPathComponent("delay")
        modelDelayURL = directory.appendingPathComponent("model-delay")
        callsURL = directory.appendingPathComponent("calls")
        pidURL = directory.appendingPathComponent("pid")
        modelDoneURL = directory.appendingPathComponent("model-done")
        try "normal\n".write(to: modeURL, atomically: true, encoding: .utf8)
        try "".write(to: devicesURL, atomically: true, encoding: .utf8)
        try "".write(to: modelsURL, atomically: true, encoding: .utf8)
        try "0\n".write(to: delayURL, atomically: true, encoding: .utf8)
        try "0\n".write(to: modelDelayURL, atomically: true, encoding: .utf8)
        try "".write(to: callsURL, atomically: true, encoding: .utf8)
        let script = """
        #!/bin/sh
        dir=$(dirname "$0")
        echo "$*" >> "$dir/calls"
        mode=$(cat "$dir/mode")
        if [ "$1" = "devices" ]; then
          if [ "$mode" = "failure" ]; then
            echo 'private stderr text' >&2
            exit 7
          fi
          if [ "$mode" = "large" ]; then
            awk 'BEGIN { print "List of devices attached"; for (i = 0; i < 5000; i++) print "LARGE device model:Bulk" }'
            exit 0
          fi
          sleep "$(cat "$dir/delay")"
          echo 'List of devices attached'
          cat "$dir/devices"
          exit 0
        fi
        if [ "$1" = "-s" ]; then
          echo $$ > "$dir/pid"
          sleep "$(cat "$dir/model-delay")"
          if [ "$mode" = "failure" ] || [ "$mode" = "model-failure" ]; then
            echo done > "$dir/model-done"
            exit 9
          fi
          serial=$2
          model=$(awk -v sn="$serial" '$1 == sn { print $2; exit }' "$dir/models")
          printf '%s\\n' "$model"
          echo done > "$dir/model-done"
          exit 0
        fi
        exit 2
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func text(_ key: String, _ value: String) throws { try value.write(to: url(key), atomically: true, encoding: .utf8) }
    func url(_ key: String) -> URL {
        switch key {
        case "mode": return modeURL
        case "devices": return devicesURL
        case "models": return modelsURL
        case "delay": return delayURL
        case "model-delay": return modelDelayURL
        case "calls": return callsURL
        case "pid": return pidURL
        default: fatalError()
        }
    }
    var calls: [String] { (try? String(contentsOf: callsURL, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [] }
    var pid: pid_t? { (try? String(contentsOf: pidURL, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
}

@main
private struct ADBMonitorTests {
    static func main() throws {
        let historyTestsPassed = ADBHistoryTests.run()
        testParser()
        try testLocator()
        try testImmediateRefreshCacheAndRecovery()
        try testHistoryIntegration()
        try testTimeoutAndStop()
        try testStaleResultsAndReentry()
        try testModelDoesNotBlockList()
        try testModelFailureFallbackAndLargeOutput()
        try testGetPropFailureFallback()
        try testReleaseAfterStop()
        try testCancelOfflineModel()
        try testQueuedNotificationAfterStop()
        print("\(checks - failures)/\(checks) checks passed")
        if failures != 0 || !historyTestsPassed { exit(1) }
    }

    static func testParser() {
        let parsed = ADBDeviceParser.parse("""
        * daemon not running; starting now at tcp:5037
        * daemon started successfully
        List of devices attached
        192.168.1.8:5555       device product:p model:Pixel_8 device_id:x
        ZED                      offline
        ALPHA                    unauthorized
        ODD                      recovery
        PIXEL                    device model:Fallback transport_id:2
        PIXEL                    offline model:Ignored
        MALFORMED
        error: closed
        UNKNOWN                 strange
        NOPERM                   no permissions model:Permission_Model
        """)
        check(parsed.map(\.serial) == ["192.168.1.8:5555", "ALPHA", "NOPERM", "ODD", "PIXEL", "ZED"], "parse/filter/sort/wireless serial")
        check(parsed.map(\.isOnline) == [true, false, false, false, true, false], "online count")
        check(parsed[4].model == "Fallback", "duplicate prefers online")
        check(parsed[3].state == .other("recovery"), "preserve recovery")
        check(parsed[2].state == .other("no permissions"), "preserve no permissions state")
        check(parsed[2].model == "Permission_Model", "no permissions keeps following model")
        check(ADBDeviceParser.parse("error: no devices\nnoise").isEmpty, "malformed and errors removed")
    }

    static func testLocator() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ADBLocator-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first/adb")
        let second = root.appendingPathComponent("second/adb")
        for url in [first, second] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let env = ADBEnvironment(explicitPath: nil, path: "\(first.deletingLastPathComponent().path):\(second.deletingLastPathComponent().path)", homeDirectory: nil, standardPaths: [])
        check(env.locate() == first.path, "PATH precedence")
        check(ADBEnvironment(explicitPath: second.path, path: first.deletingLastPathComponent().path, homeDirectory: nil, standardPaths: []).locate() == second.path, "ADB_PATH precedence")
        let homeADB = root.appendingPathComponent("Library/Android/sdk/platform-tools/adb")
        try FileManager.default.createDirectory(at: homeADB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: homeADB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: homeADB.path)
        check(ADBEnvironment(explicitPath: nil, path: nil, homeDirectory: root.path, standardPaths: []).locate() == homeADB.path, "home SDK path")
        check(ADBEnvironment(explicitPath: nil, path: nil, homeDirectory: nil, standardPaths: []).locate() == nil, "missing executable")
        let missing = ADBMonitor(executable: nil, refreshInterval: 2)
        check(missing.state.error == .executableNotFound, "missing executable distinguishable")
    }

    static func testImmediateRefreshCacheAndRecovery() throws {
        let adb = try TestADB()
        try adb.text("devices", "SIM1 device model:Fallback\nSIM2 offline\n")
        try adb.text("models", "SIM1 Model_One\n")
        let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 60)
        check(adb.calls.isEmpty && monitor.state.devices.isEmpty, "init does not execute")
        monitor.start()
        check(waitUntil(stateWaitTimeout) { monitor.state.devices.count == 2 && monitor.state.devices[0].model == "Model_One" }, "start immediate query and model")
        check(adb.calls == ["devices -l", "-s SIM1 shell getprop ro.product.model"], "model command arguments and count")
        monitor.refresh()
        check(waitUntil(stateWaitTimeout) { adb.calls.filter { $0 == "devices -l" }.count == 2 }, "manual refresh")
        check(adb.calls.filter { $0.contains("getprop") }.count == 1, "model cached while online")
        try adb.text("devices", "SIM1 offline\nSIM2 offline\n")
        check(refreshUntil(monitor) { monitor.state.devices.allSatisfy { !$0.isOnline } && monitor.state.devices[0].model == nil }, "offline clears model cache")
        try adb.text("devices", "SIM1 device model:Fallback\n")
        check(refreshUntil(monitor) { monitor.state.devices.first?.isOnline == true && monitor.state.devices[0].model == "Model_One" }, "reconnect rereads model")
        check(adb.calls.filter { $0.contains("getprop") }.count == 2, "model read once per online connection")
        try adb.text("mode", "failure")
        check(refreshUntil(monitor) { monitor.state.error == .commandFailed }, "query failure typed error")
        check(monitor.state.devices.first?.serial == "SIM1", "failed refresh retains last successful list")
        let failedCalls = adb.calls.count
        monitor.stop()
        monitor.start()
        check(waitUntil(stateWaitTimeout) { monitor.state.isRunning && adb.calls.count > failedCalls }, "restart after failure")
        check(monitor.state.error == .commandFailed, "start retains previous error until success")
        try adb.text("mode", "normal")
        check(refreshUntil(monitor) { monitor.state.error == nil }, "recovery clears error")
        monitor.stop()
    }

    static func testHistoryIntegration() throws {
        let adb = try TestADB()
        var now = Date(timeIntervalSince1970: 10_000)
        let store = ADBDeviceHistoryStore(now: { now })
        try adb.text("devices", "H1 device model:One\nH2 offline\n")
        let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 60, historyStore: store)
        monitor.start()
        check(waitUntil(stateWaitTimeout) { monitor.state.history.count == 2 && monitor.state.history.allSatisfy(\.isConnected) },
              "successful snapshots record every listed device as connected")
        now = now.addingTimeInterval(10)
        try adb.text("devices", "")
        check(refreshUntil(monitor) { monitor.state.history.allSatisfy { !$0.isConnected } },
              "successful empty snapshot closes connection records")
        let historyBeforeFailure = monitor.state.history
        try adb.text("mode", "failure")
        check(refreshUntil(monitor) { monitor.state.error == .commandFailed }, "history integration sees command failure")
        check(monitor.state.history == historyBeforeFailure, "failed refresh must not fabricate departures")
        monitor.stop()
    }

    static func testTimeoutAndStop() throws {
        let adb = try TestADB()
        try adb.text("delay", "5")
        let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 60, timeout: 0.2)
        monitor.start()
        check(waitUntil(stateWaitTimeout) { monitor.state.error == .timedOut }, "command timeout")
        monitor.stop()
        try adb.text("delay", "0")
        try adb.text("devices", "SLOW device\n")
        try adb.text("model-delay", "5")
        monitor.start()
        check(waitUntil(stateWaitTimeout) { adb.pid != nil }, "model process started")
        let stopped = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { monitor.stop(); stopped.signal() }
        check(stopped.wait(timeout: .now() + 1) == .success, "stop returns promptly")
        check(monitor.state.error == nil && !monitor.state.isRunning, "stop is not reported as timeout")
        if let pid = adb.pid {
            check(waitUntil(stateWaitTimeout) { kill(pid, 0) != 0 }, "stop kills in-flight process")
        } else {
            check(false, "stop kills in-flight process")
        }
        try adb.text("devices", "OLD device\n")
        try adb.text("mode", "failure")
        let oldCallCount = adb.calls.count
        monitor.start()
        check(waitUntil(stateWaitTimeout) { adb.calls.count > oldCallCount }, "old generation command started")
        monitor.stop()
        let snapshot = monitor.state
        let stoppedCallCount = adb.calls.count
        try adb.text("mode", "normal")
        try adb.text("devices", "NEW device\n")
        check(!waitUntil(0.5) { adb.calls.count > stoppedCallCount }, "stopped monitor issues no more commands")
        check(monitor.state == snapshot, "stopped monitor does not publish late results")
    }

    static func testStaleResultsAndReentry() throws {
        let adb = try TestADB()
        try adb.text("delay", "0.4")
        try adb.text("devices", "FIRST device\n")
        let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 60)
        monitor.start()
        check(waitUntil(stateWaitTimeout) { monitor.state.devices.first?.serial == "FIRST" }, "first result")
        monitor.stop()
        monitor.start()
        monitor.stop()
        try adb.text("devices", "SECOND device\n")
        monitor.start()
        check(waitUntil(stateWaitTimeout) { monitor.state.devices.first?.serial == "SECOND" }, "restart gets new result")
        let previousCalls = adb.calls.filter { $0 == "devices -l" }.count
        try adb.text("delay", "5")
        monitor.refresh()
        check(waitUntil(stateWaitTimeout) { adb.calls.filter { $0 == "devices -l" }.count == previousCalls + 1 }, "refresh starts once")
        monitor.refresh()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        check(adb.calls.filter { $0 == "devices -l" }.count == previousCalls + 1, "refresh is non-reentrant")
        monitor.stop()
    }

    static func testModelFailureFallbackAndLargeOutput() throws {
        let adb = try TestADB()
        try adb.text("devices", "FALLBACK device model:Row_Model\n")
        try adb.text("models", "FALLBACK \n")
        let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 60)
        monitor.start()
        check(waitUntil(stateWaitTimeout) {
            monitor.state.devices.first?.model == "Row_Model"
                && adb.calls.contains("-s FALLBACK shell getprop ro.product.model")
                && (try? String(contentsOf: adb.modelDoneURL, encoding: .utf8)) != nil
        }, "empty model falls back to row")
        monitor.stop()

        try adb.text("mode", "large")
        let bulk = ADBMonitor(executable: adb.executable.path, refreshInterval: 60)
        bulk.start()
        check(waitUntil(stateWaitTimeout) { bulk.state.devices.first?.serial == "LARGE" }, "large stdout drained without deadlock")
        bulk.stop()

        let invalid = adb.directory.appendingPathComponent("invalid-adb")
        try FileManager.default.copyItem(at: adb.executable, to: invalid)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: invalid.path)
        let broken = ADBMonitor(executable: invalid.path, refreshInterval: 60)
        broken.start()
        check(waitUntil(stateWaitTimeout) { broken.state.error == .commandFailed }, "launch failure typed error")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: invalid.path)
        try adb.text("mode", "normal")
        try adb.text("devices", "RECOVERED device\n")
        check(refreshUntil(broken) { broken.state.error == nil && broken.state.devices.first?.serial == "RECOVERED" }, "synchronous launch failure allows retry")
        broken.stop()
    }

    static func testGetPropFailureFallback() throws {
        let adb = try TestADB()
        try adb.text("devices", "GETPROP device model:Row_Model\n")
        try adb.text("models", "GETPROP Ignored\n")
        try adb.text("mode", "model-failure")
        let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 60)
        monitor.start()
        check(waitUntil(stateWaitTimeout) {
            monitor.state.devices.first?.model == "Row_Model"
                && adb.calls.contains("-s GETPROP shell getprop ro.product.model")
                && (try? String(contentsOf: adb.modelDoneURL, encoding: .utf8)) != nil
        }, "getprop nonzero exit keeps row fallback")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        check(refreshUntil(monitor) { adb.calls.filter { $0 == "devices -l" }.count == 2 }, "refresh succeeds after getprop failure")
        check(adb.calls.filter { $0.contains("getprop") }.count == 1, "failed getprop is not retried while online")
        check(monitor.state.devices.first?.model == "Row_Model" && monitor.state.error == nil, "getprop failure preserves fallback without list error")
        monitor.stop()
    }

    static func testReleaseAfterStop() throws {
        let adb = try TestADB()
        try adb.text("devices", "RELEASE device\n")
        try adb.text("model-delay", "5")
        weak var weakMonitor: ADBMonitor?
        do {
            let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 60)
            weakMonitor = monitor
            monitor.start()
            check(waitUntil(stateWaitTimeout) { adb.pid != nil }, "release test process started")
            monitor.stop()
        }
        check(weakMonitor == nil, "monitor deallocates immediately after stop")
        if let pid = adb.pid { check(waitUntil(stateWaitTimeout) { kill(pid, 0) != 0 }, "released monitor leaves no process") }
    }

    static func testCancelOfflineModel() throws {
        let adb = try TestADB()
        try adb.text("devices", "RECONNECT device\n")
        try adb.text("model-delay", "0.5")
        try adb.text("models", "RECONNECT Fresh\n")
        let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 60)
        monitor.start()
        check(waitUntil(stateWaitTimeout) { adb.pid != nil }, "slow model started")
        try adb.text("devices", "RECONNECT offline\n")
        check(refreshUntil(monitor) { monitor.state.devices.first?.isOnline == false }, "device goes offline")
        try adb.text("devices", "RECONNECT device\n")
        check(refreshUntil(monitor) { monitor.state.devices.first?.model == "Fresh" }, "reconnect after model cancellation resolves again")
        check(adb.calls.filter { $0.contains("getprop") }.count == 2, "canceled offline model is reread")
        monitor.stop()
    }

    static func testQueuedNotificationAfterStop() throws {
        let adb = try TestADB()
        try adb.text("devices", "QUEUED device model:Backup\n")
        try adb.text("model-delay", "0.2")
        let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 60)
        var stopped = false
        var stale = 0
        monitor.onChange = { state in
            if stopped && state.isRunning { stale += 1 }
        }
        monitor.start()
        // Keep the main thread busy so notifications queue behind this block.
        let deadline = Date().addingTimeInterval(stateWaitTimeout)
        while monitor.state.devices.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        check(monitor.state.devices.first?.serial == "QUEUED", "queued notification fixture has device")
        monitor.stop()
        stopped = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(stale == 0, "queued online snapshots not delivered after stop")
    }

    static func testModelDoesNotBlockList() throws {
        let adb = try TestADB()
        try adb.text("devices", "MODELSLOW device\n")
        try adb.text("model-delay", "1")
        try adb.text("models", "MODELSLOW Resolved\n")
        let monitor = ADBMonitor(executable: adb.executable.path, refreshInterval: 0.25)
        var notificationOnMain = false
        monitor.onChange = { _ in notificationOnMain = Thread.isMainThread }
        monitor.start()
        check(waitUntil(stateWaitTimeout) { monitor.state.devices.first?.isOnline == true }, "row visible before slow model")
        check(monitor.state.devices.first?.model == nil, "model pending does not block")
        check(waitUntil(stateWaitTimeout) { monitor.state.devices.first?.model == "Resolved" }, "model completion publishes")
        check(adb.calls.filter { $0 == "devices -l" }.count >= 3, "timer refreshes every interval")
        check(notificationOnMain, "notifications delivered on main thread")
        monitor.stop()
        let count = adb.calls.count
        check(!waitUntil(0.4) { adb.calls.count > count }, "stop cancels timer")
    }
}
