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
            check(false, "Device row must show SN with an accessible Copy SN button immediately to its right")
            return
        }
        guard let stack = row as? NSStackView else {
            check(false, "Device row must remain a horizontal stack")
            return
        }
        let serialIndex = stack.arrangedSubviews.firstIndex(of: serial)
        let buttonIndex = stack.arrangedSubviews.firstIndex(of: button)
        check(serialIndex != nil && buttonIndex == serialIndex.map({ $0 + 1 }), "Copy button must be the arranged subview immediately after SN")
        check(button.frame.minX >= serial.frame.maxX && abs(button.frame.midY - serial.frame.midY) < 1,
              "Copy button must sit to the right of SN on the same row")
        if let model = descendants(row).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == "Pixel" }) {
            check(button.frame.maxX <= model.frame.minX, "Copy button must not overlap the model label")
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
        window.orderFrontRegardless()
        row.layoutSubtreeIfNeeded()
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
