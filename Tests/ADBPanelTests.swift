import Cocoa

/// Real AppKit regression for the ADB device row. Run with Kit/scripts/run-adb-ui-tests.py.
/// The copy action uses a private named pasteboard, never the user's clipboard.
@main
struct ADBPanelTests {
    private static var failures = 0
    private static var checks = 0

    static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        testCopyButtonPlacementAndAction()
        testEachRowCopiesItsOwnSerial()
        testHistoryListRendering()
        testHistoryPopoverEdgeSelection()
        testHistorySubmenu()
        testSingleConnectionHistorySubmenu()
        testHistoryPopoverHoverLifecycle()
        testRowStatusBackgroundColors()
        testWirelessDisconnectButton()
        print("ADBPanel: \(checks - failures)/\(checks) checks passed (\(Bundle.main.preferredLocalizations.joined(separator: ",")))")
        exit(failures == 0 ? 0 : 1)
    }

    private static func testCopyButtonPlacementAndAction() {
        let device = ADBDevice(serial: "SERIAL-123", state: .online, fallbackModel: "Pixel", resolvedModel: nil)
        let status = ADBStatusItem()
        let row = mountedRow(status.deviceRow(device))
        let serial = descendants(row).compactMap { $0 as? NSTextField }.first { $0.stringValue == device.serial }
        let button = descendants(row).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == adbString("Copy SN") }
        guard let serial, let button else {
            check(false, "Device row must show SN with an accessible Copy SN button to its left")
            return
        }
        guard let stack = row as? NSStackView else {
            check(false, "Device row must remain a horizontal stack")
            return
        }
        let serialIndex = stack.arrangedSubviews.firstIndex(of: serial)
        let buttonIndex = stack.arrangedSubviews.firstIndex(of: button)
        check(buttonIndex == 0 && serialIndex == 1, "Copy button must be the leftmost arranged subview with SN immediately after it")
        let buttonRect = button.alignmentRect(forFrame: button.frame)
        check(buttonRect.maxX <= serial.frame.minX && abs(buttonRect.midY - serial.frame.midY) < 1,
              "Copy button must sit to the left of SN on the same row; serial=\(serial.frame), button=\(buttonRect)")
        let labels = descendants(row).compactMap { $0 as? NSTextField }
        let model = labels.first { $0.stringValue == "Pixel" }
        let state = labels.first { $0.stringValue.contains(adbString("Online")) }
        if let model, let state {
            check(serial.frame.maxX <= model.frame.minX && model.frame.maxX <= state.frame.minX,
                  "Columns must not overlap: SN=\(serial.frame), model=\(model.frame), state=\(state.frame)")
            check(model.frame.width >= 140, "Model column must be wide enough to show more of the model name; got \(model.frame.width)")
            let stateRect = state.alignmentRect(forFrame: state.frame)
            check(state.alignment == .right && abs(stateRect.maxX - row.bounds.maxX) < 1,
                  "State must be right-aligned at the far right edge; state=\(stateRect), row=\(row.bounds)")
        } else {
            check(false, "Device row must show model and state labels")
        }
        let secondDevice = ADBDevice(serial: "172.23.160.98:5555", state: .online, fallbackModel: "Pixel", resolvedModel: nil)
        let secondRow = mountedRow(status.deviceRow(secondDevice))
        if let secondStack = secondRow as? NSStackView,
           let secondButton = secondStack.arrangedSubviews.first as? NSButton,
           let secondSerial = secondStack.arrangedSubviews.dropFirst().first as? NSTextField,
           let secondState = descendants(secondRow).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue.contains(adbString("Online")) }),
           let state {
            check(abs(secondButton.frame.minX - button.frame.minX) < 1 &&
                  abs(secondSerial.frame.minX - serial.frame.minX) < 1 &&
                  abs(secondState.frame.minX - state.frame.minX) < 1,
                  "Copy button, SN and state columns must align across rows with different SN lengths")
        } else {
            check(false, "Second device row must contain button, SN and state columns")
        }
        check(button.image != nil && button.toolTip?.contains(device.serial) == true,
              "Copy button must have an icon and a tooltip containing the exact SN")

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("eu.exelban.Stats.ADBPanelTests.\(UUID().uuidString)"))
        pasteboard.setString("old clipboard value", forType: .string)
        guard button.responds(to: NSSelectorFromString("setPasteboard:")) else {
            check(false, "Copy button must expose an injectable pasteboard for side-effect-free tests")
            return
        }
        button.setValue(pasteboard, forKey: "pasteboard")
        button.performClick(nil)
        check(pasteboard.string(forType: .string) == device.serial, "Copy action must replace clipboard contents with the exact SN")
        guard let panel = Mirror(reflecting: status).children.first(where: { $0.label == "panel" })?.value as? NSView else {
            check(false, "ADB status item must expose its panel to the toast presenter")
            return
        }
        let panelWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: panel.frame.width, height: panel.frame.height),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        panelWindow.contentView?.addSubview(panel)
        panelWindow.orderFrontRegardless()
        check(descendants(panel).contains { $0 is NSTextField && ($0 as? NSTextField)?.stringValue == adbString("Copied SN") },
              "Successful copy must show a localized toast")
        panel.layoutSubtreeIfNeeded()
        if let label = descendants(panel).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == adbString("Copied SN") }),
           let toast = label.superview {
            check(toast.frame.width > 0 && abs(toast.frame.height - 26) < 1 && panel.bounds.contains(toast.frame),
                  "Toast must have a usable centered frame inside the ADB panel; got \(toast.frame), panel=\(panel.frame), bounds=\(panel.bounds), flipped=\(panel.isFlipped), toastFlipped=\(toast.isFlipped)")
            toast.alphaValue = 1
            check(toast.hitTest(.zero) == nil, "Toast must not intercept device-row clicks")
        } else {
            check(false, "Toast label must have a toast container")
        }
        waitUntil(timeout: 2) {
            !descendants(panel).contains { $0 is NSTextField && ($0 as? NSTextField)?.stringValue == adbString("Copied SN") }
        }
        check(!descendants(panel).contains { $0 is NSTextField && ($0 as? NSTextField)?.stringValue == adbString("Copied SN") },
              "Copy toast must dismiss automatically")
        pasteboard.releaseGlobally()
    }

    private static func testHistoryListRendering() {
        let now = Date()
        let current = ADBDeviceHistory(
            serial: "CURRENT-SN", model: "Current model", firstSeenAt: now.addingTimeInterval(-100),
            lastActivityAt: now, records: [ADBConnectionRecord(connectedAt: now.addingTimeInterval(-10))]
        )
        let old = ADBDeviceHistory(
            serial: "OLD-SN", model: "Old model", firstSeenAt: now.addingTimeInterval(-200),
            lastActivityAt: now.addingTimeInterval(-20),
            records: [ADBConnectionRecord(connectedAt: now.addingTimeInterval(-30), disconnectedAt: now.addingTimeInterval(-20))]
        )
        let status = ADBStatusItem()
        status.render(ADBMonitorState(isRunning: true, devices: [], error: nil, history: [current, old]))
        guard let rows = Mirror(reflecting: status).children.first(where: { $0.label == "rows" })?.value as? NSStackView else {
            check(false, "ADB status item must expose its device list")
            return
        }
        check(rows.arrangedSubviews.count == 2, "History must render even when no devices are currently connected")
        let serials = descendants(rows).compactMap { $0 as? NSTextField }.map(\.stringValue)
        let currentIndex = serials.firstIndex(of: "CURRENT-SN") ?? Int.max
        let oldIndex = serials.firstIndex(of: "OLD-SN") ?? -1
        check(currentIndex < oldIndex,
              "History rows must preserve newest/current-first ordering")
        check(serials.contains { $0.contains(adbString("Disconnected")) }, "Disconnected history must show a departed state")
        check(!serials.contains(adbString("No ADB devices")), "Stored history must replace the empty-state row")
        if let oldRow = rows.arrangedSubviews.dropFirst().first, let button = copyButton(in: oldRow) {
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("eu.exelban.Stats.ADBPanelTests.\(UUID().uuidString)"))
            button.setValue(pasteboard, forKey: "pasteboard")
            button.performClick(nil)
            check(pasteboard.string(forType: .string) == "OLD-SN", "Historical rows must copy their own SN")
            pasteboard.releaseGlobally()
        } else {
            check(false, "Historical row must retain the copy button")
        }
    }

    private static func testHistoryPopoverEdgeSelection() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        check(ADBHistoryPopoverController.preferredEdge(
            rowFrame: NSRect(x: 100, y: 400, width: 408, height: 33), screenFrame: screen
        ) == .maxX, "Use the right side when enough screen space is available")
        check(ADBHistoryPopoverController.preferredEdge(
            rowFrame: NSRect(x: 1_000, y: 400, width: 408, height: 33), screenFrame: screen
        ) == .minX, "Use the left side when the right side cannot fit the submenu")
        check(ADBHistoryPopoverController.preferredEdge(
            rowFrame: NSRect(x: 550, y: 400, width: 340, height: 33), screenFrame: screen, contentWidth: 340
        ) == .maxX, "When neither side has full clearance, choose the side with more space")
    }

    private static func testHistorySubmenu() {
        let now = Date()
        let records = (0..<12).map { index -> ADBConnectionRecord in
            let connected = now.addingTimeInterval(-Double(index + 1) * 60)
            return ADBConnectionRecord(connectedAt: connected,
                                       disconnectedAt: index == 0 ? nil : connected.addingTimeInterval(30))
        }
        let history = ADBDeviceHistory(
            serial: "HISTORY-SN", model: "History model", firstSeenAt: now.addingTimeInterval(-1_000),
            lastActivityAt: now, records: records
        )
        let status = ADBStatusItem()
        status.render(ADBMonitorState(isRunning: true, devices: [], error: nil, history: [history]))
        guard let rows = Mirror(reflecting: status).children.first(where: { $0.label == "rows" })?.value as? NSStackView,
              let popover = Mirror(reflecting: status).children.first(where: { $0.label == "popover" })?.value as? NSPopover,
              let row = rows.arrangedSubviews.first else {
            check(false, "History submenu test requires a rendered device row")
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        let anchor = NSView(frame: NSRect(x: 20, y: 20, width: 100, height: 30))
        window.contentView?.addSubview(anchor)
        window.orderFrontRegardless()
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        row.layoutSubtreeIfNeeded()

        row.mouseEntered(with: NSEvent())
        waitUntil(timeout: 2) { historyEventLabels().count == 10 }
        check(historyEventLabels().count == 10, "Hover submenu must show at most ten connection records")
        let labels = allWindowSubviews().compactMap { $0 as? NSTextField }
        check(labels.contains { $0.stringValue == adbString("Connection history") }, "Submenu must show its history title")
        check(labels.contains { $0.stringValue == "HISTORY-SN" }, "Submenu must identify the hovered device")
        check(labels.contains { $0.identifier?.rawValue == "adb-history-event" && $0.stringValue.contains(adbString("Now")) },
              "Active connection must render as connected until now")
        let visibleEvents = historyEventLabels()
        check(visibleEvents.allSatisfy { $0.frame.width > 0 && $0.frame.height > 0 },
              "History event labels must have a visible layout frame: \(visibleEvents.map(\.frame))")
        if let panel = visibleEvents.first?.superview {
            check(visibleEvents.allSatisfy { panel.convert($0.frame, from: $0.superview).intersects(panel.bounds) },
                  "History event labels must lie inside the submenu panel")
        }
        check(popover.isShown, "Opening the history submenu must not close the main ADB popover")

        row.mouseExited(with: NSEvent())
        waitUntil(timeout: 2) { historyEventLabels().isEmpty }
        let controller = Mirror(reflecting: status).children.first(where: { $0.label == "historyPopover" })?.value as? ADBHistoryPopoverController
        check(historyEventLabels().isEmpty && controller?.isVisible == false,
              "Leaving the row must dismiss the history submenu; visible=\(String(describing: controller?.isVisible))")
        popover.performClose(nil)
    }

    private static func testSingleConnectionHistorySubmenu() {
        let now = Date()
        let firstConnection = ADBDeviceHistory(
            serial: "FIRST-SN", model: "First model", firstSeenAt: now, lastActivityAt: now,
            records: [ADBConnectionRecord(connectedAt: now.addingTimeInterval(-30))]
        )
        let departed = ADBDeviceHistory(
            serial: "LEFT-SN", model: "Left model", firstSeenAt: now, lastActivityAt: now,
            records: [ADBConnectionRecord(connectedAt: now.addingTimeInterval(-120), disconnectedAt: now.addingTimeInterval(-60))]
        )
        let status = ADBStatusItem()
        status.render(ADBMonitorState(isRunning: true, devices: [], error: nil, history: [firstConnection, departed]))
        guard let rows = Mirror(reflecting: status).children.first(where: { $0.label == "rows" })?.value as? NSStackView,
              let popover = Mirror(reflecting: status).children.first(where: { $0.label == "popover" })?.value as? NSPopover,
              let row = rows.arrangedSubviews.first else {
            check(false, "Single-connection submenu test requires a rendered row")
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        let anchor = NSView(frame: NSRect(x: 20, y: 20, width: 100, height: 30))
        window.contentView?.addSubview(anchor)
        window.orderFrontRegardless()
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        row.mouseEntered(with: NSEvent())
        waitUntil(timeout: 2) { historyEventLabels().contains { $0.stringValue.contains(adbString("Now")) } }
        let labels = historyEventLabels().map(\.stringValue)
        check(labels.count == 1 && labels.first?.contains(adbString("Now")) == true && labels.first?.contains(":") == true,
              "First connection must show its connection time until now: \(labels)")
        check(labels.first?.contains(adbString("Left")) == false, "An active connection must not show a leave time")

        row.mouseExited(with: NSEvent())
        waitUntil(timeout: 2) { historyEventLabels().isEmpty }
        let secondRow = rows.arrangedSubviews.dropFirst().first
        secondRow?.mouseEntered(with: NSEvent())
        waitUntil(timeout: 2) { historyEventLabels().contains { $0.stringValue.contains(adbString("Left")) } }
        let departedLabels = historyEventLabels().map(\.stringValue)
        check(departedLabels.count == 1 && departedLabels.first?.contains(adbString("Left")) == true && departedLabels.first?.contains(":") == true,
              "Departed device must show its leave time: \(departedLabels)")
        secondRow?.mouseExited(with: NSEvent())
        waitUntil(timeout: 2) { historyEventLabels().isEmpty }
        popover.performClose(nil)
        status.stop()
    }

    private static func testHistoryPopoverHoverLifecycle() {
        let now = Date()
        let history = ADBDeviceHistory(
            serial: "HOVER-SN", firstSeenAt: now, lastActivityAt: now,
            records: [ADBConnectionRecord(connectedAt: now)]
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        let row = NSView(frame: NSRect(x: 20, y: 20, width: 200, height: 33))
        window.contentView?.addSubview(row)
        window.orderFrontRegardless()
        let controller = ADBHistoryPopoverController()
        controller.scheduleShow(history: history, relativeTo: row, delay: 0.02)
        waitUntil(timeout: 1) { controller.isVisible }
        check(controller.isVisible, "Hover delay must open the history popover")
        controller.scheduleHide(delay: 0.2)
        controller.cancelPendingHide()
        waitUntil(timeout: 0.3) { false }
        check(controller.isVisible, "Entering the submenu must cancel a pending close")
        controller.scheduleHide(delay: 0.02)
        waitUntil(timeout: 1) { !controller.isVisible }
        check(!controller.isVisible, "Leaving both row and submenu must close the popover")
        controller.hide()
    }

    private static func testWirelessDisconnectButton() {
        let status = ADBStatusItem()
        let wireless = ADBDevice(serial: "172.23.160.98:5555", state: .online, fallbackModel: "msmnile_au_for_arm64", resolvedModel: nil)
        let usb = ADBDevice(serial: "15ax08tq6n5buho2", state: .online, fallbackModel: "H300", resolvedModel: nil)
        let wirelessRow = mountedRow(status.deviceRow(wireless))
        let usbRow = mountedRow(status.deviceRow(usb))
        let disconnectButton = descendants(wirelessRow).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == adbString("Disconnect") }
        check(disconnectButton != nil, "Wireless ADB device row must show a Disconnect button")
        check(descendants(usbRow).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == adbString("Disconnect") } == nil,
              "USB device row must not show a Disconnect button")
        let wirelessLabels = descendants(wirelessRow).compactMap { $0 as? NSTextField }
        let serial = wirelessLabels.first { $0.stringValue == wireless.serial }
        let state = wirelessLabels.first { $0.stringValue.contains(adbString("Online")) }
        if let serial, let state, let button = disconnectButton {
            let serialRect = serial.alignmentRect(forFrame: serial.frame)
            let buttonRect = button.alignmentRect(forFrame: button.frame)
            let stateRect = state.alignmentRect(forFrame: state.frame)
            let textWidth = (wireless.serial as NSString).size(withAttributes: [.font: serial.font!]).width
            check(serialRect.width >= textWidth, "IP:port SN must be fully visible; width \(serialRect.width) < \(textWidth)")
            check(buttonRect.minX >= serialRect.maxX && buttonRect.maxX <= stateRect.minX,
                  "Disconnect button must sit between SN/model and state; serial=\(serialRect), button=\(buttonRect), state=\(stateRect)")
            check(state.alignment == .right && abs(stateRect.maxX - wirelessRow.bounds.maxX) < 1,
                  "State must remain at the far right; state=\(stateRect), row=\(wirelessRow.bounds)")
            check(button.toolTip?.contains(wireless.serial) == true, "Disconnect button tooltip must include the wireless serial")
        } else {
            check(false, "Wireless row must contain SN, state and disconnect button")
        }

        var disconnectedSerial: String?
        status.disconnectExecutor = { serial, completion in
            disconnectedSerial = serial
            completion(.success(()))
        }
        disconnectButton?.performClick(nil)
        check(disconnectedSerial == wireless.serial, "Disconnect must target the row's wireless serial")
        guard let panel = Mirror(reflecting: status).children.first(where: { $0.label == "panel" })?.value as? NSView else {
            check(false, "ADB status item must expose its panel to the disconnect toast presenter")
            return
        }
        check(descendants(panel).contains { $0 is NSTextField && ($0 as? NSTextField)?.stringValue == adbString("ADB disconnected") },
              "Successful disconnect must show a localized toast")

        let failingStatus = ADBStatusItem()
        let failingRow = mountedRow(failingStatus.deviceRow(wireless))
        let failingButton = descendants(failingRow).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == adbString("Disconnect") }
        failingStatus.disconnectExecutor = { _, completion in
            completion(.failure(NSError(domain: "ADB", code: 1, userInfo: nil)))
        }
        failingButton?.performClick(nil)
        if let failingPanel = Mirror(reflecting: failingStatus).children.first(where: { $0.label == "panel" })?.value as? NSView {
            check(descendants(failingPanel).contains { $0 is NSTextField && ($0 as? NSTextField)?.stringValue == adbString("Disconnect failed") },
                  "Failed disconnect must show a localized failure toast")
        } else {
            check(false, "ADB status item must expose its panel to the failure toast presenter")
        }
    }

    private static func testRowStatusBackgroundColors() {
        let status = ADBStatusItem()
        let online = ADBDevice(serial: "ONLINE-SN", state: .online, fallbackModel: "Online", resolvedModel: nil)
        let offline = ADBDevice(serial: "OFFLINE-SN", state: .offline, fallbackModel: "Offline", resolvedModel: nil)
        let onlineRow = mountedRow(status.deviceRow(online))
        let offlineRow = mountedRow(status.deviceRow(offline))
        guard let onlineColor = rowBackgroundColor(onlineRow), let offlineColor = rowBackgroundColor(offlineRow) else {
            check(false, "Device rows must have a status background color")
            return
        }
        check(onlineColor.greenComponent > onlineColor.redComponent && onlineColor.greenComponent > onlineColor.blueComponent &&
              onlineColor.alphaComponent > 0.05 && onlineColor.alphaComponent < 0.5,
              "Online device row must use a light green background; got \(onlineColor)")
        check(abs(offlineColor.redComponent - offlineColor.greenComponent) < 0.05 &&
              abs(offlineColor.greenComponent - offlineColor.blueComponent) < 0.05 &&
              offlineColor.alphaComponent > 0.05 && offlineColor.alphaComponent < 0.5,
              "Offline device row must use a light gray background; got \(offlineColor)")

        let now = Date()
        let departed = ADBDeviceHistory(
            serial: "LEFT-SN", model: "Left", firstSeenAt: now.addingTimeInterval(-120),
            lastActivityAt: now.addingTimeInterval(-60),
            records: [ADBConnectionRecord(connectedAt: now.addingTimeInterval(-120), disconnectedAt: now.addingTimeInterval(-60))]
        )
        status.render(ADBMonitorState(isRunning: true, devices: [], error: nil, history: [departed]))
        if let rows = Mirror(reflecting: status).children.first(where: { $0.label == "rows" })?.value as? NSStackView,
           let historyRow = rows.arrangedSubviews.first,
           let historyColor = rowBackgroundColor(historyRow) {
            check(abs(historyColor.redComponent - historyColor.greenComponent) < 0.05 &&
                  abs(historyColor.greenComponent - historyColor.blueComponent) < 0.05,
                  "Disconnected history row must use a light gray background; got \(historyColor)")
        } else {
            check(false, "Disconnected history row must have a gray background")
        }
    }

    private static func rowBackgroundColor(_ row: NSView) -> NSColor? {
        guard let cg = row.layer?.backgroundColor, let color = NSColor(cgColor: cg)?.usingColorSpace(.sRGB) else { return nil }
        return color
    }

    private static func historyEventLabels() -> [NSTextField] {
        allWindowSubviews().compactMap { $0 as? NSTextField }
            .filter { label in
                guard label.identifier?.rawValue == "adb-history-event" else { return false }
                return label.window?.isVisible == true && !label.isHiddenOrHasHiddenAncestor
            }
    }

    private static func allWindowSubviews() -> [NSView] {
        NSApp.windows.flatMap { window in window.contentView.map { descendants($0) } ?? [] }
    }

    private static func testEachRowCopiesItsOwnSerial() {
        let first = ADBDevice(serial: "FIRST-SN", state: .online, fallbackModel: "One", resolvedModel: nil)
        let second = ADBDevice(serial: "SECOND-SN", state: .offline, fallbackModel: "Two", resolvedModel: nil)
        let firstRow = mountedRow(ADBStatusItem().deviceRow(first))
        let secondRow = mountedRow(ADBStatusItem().deviceRow(second))
        guard let firstButton = copyButton(in: firstRow), let secondButton = copyButton(in: secondRow) else {
            check(false, "Every device row must contain its own copy button")
            return
        }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("eu.exelban.Stats.ADBPanelTests.\(UUID().uuidString)"))
        guard firstButton.responds(to: NSSelectorFromString("setPasteboard:")),
              secondButton.responds(to: NSSelectorFromString("setPasteboard:")) else {
            check(false, "Copy buttons must support an injected pasteboard")
            return
        }
        firstButton.setValue(pasteboard, forKey: "pasteboard")
        secondButton.setValue(pasteboard, forKey: "pasteboard")
        firstButton.performClick(nil)
        check(pasteboard.string(forType: .string) == first.serial, "First row must copy its own SN")
        secondButton.performClick(nil)
        check(pasteboard.string(forType: .string) == second.serial, "Second row must not reuse the first row's SN")
        pasteboard.releaseGlobally()
    }

    private static func copyButton(in row: NSView) -> NSButton? {
        descendants(row).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == adbString("Copy SN") }
    }

    private static func mountedRow(_ row: NSView) -> NSView {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 408, height: 33),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.contentView?.addSubview(row)
        row.setFrameOrigin(.zero)
        row.setFrameSize(NSSize(width: 448, height: 33))
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return row
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    private static func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }
}
