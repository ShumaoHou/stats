import Cocoa

/// Standalone AppKit regression tests; run with Kit/scripts/run-quick-actions-tests.py.
/// Actions are replaced before any click, so tests never change power settings or start the screen saver.
@main
struct QuickActionsLayoutTests {
    private static var failures = 0
    private static var checks = 0
    private static var clickedIDs: [String] = []

    static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let sleepTestsPassed = ClamshellSleepTests.run()
        let lifecycleTestsPassed = QuickActionsLifecycleTests.run()
        let systemTestsPassed = QuickActionSystemTests.run()
        let cpuRamWidgetTestsPassed = CpuRamWidgetTests.run()
        let displayProfileTestsPassed = DisplayProfileTests.run()
        let updaterSigningTestsPassed = UpdaterSigningTests.run()
        verifyUnavailableButton()
        verifyCpuRamSelector()
        verifyWidgetBorder()
        verifyToggleAppearance()
        check(QuickActionsManager.shared.actions.map { $0.id } == ["keep_awake", "clamshell_sleep", "screensaver", "lock_screen", "low_power_mode", "display_profile"],
              "The default strip must expose all six requested actions in order")
        if Bundle.main.preferredLocalizations.first == "zh-Hans" {
            check(Array(QuickActionsManager.shared.actions.suffix(3)).map { $0.title } == ["锁屏", "省电模式", "显示器配置"],
                  "New actions must have Chinese names instead of English fallbacks")
        }
        QuickActionsManager.shared.actions = QuickActionsManager.shared.actions.map { original in
            var item = original
            item.action = { action, completion in
                clickedIDs.append(action.id)
                completion(true)
            }
            return item
        }

        for module in [ModuleType.combined, .CPU] {
            let body = PopupWrapper(module, frame: NSRect(x: 0, y: 0, width: 264, height: 250))
            let window = PopupWindow(title: module == .combined ? "Combined modules" : "CPU", module: module, view: body) { _ in }
            defer { window.orderOut(nil) }
            guard let root = window.contentView as? PopupView,
                  let bar = root.subviews.compactMap({ $0 as? QuickActionsView }).first else {
                check(false, "Popup must contain a quick-action strip")
                continue
            }

            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                for height: CGFloat in [250, 400, 200] {
                    body.setFrameSize(NSSize(width: 264, height: height))
                    body.sizeCallback?(body.frame.size)
                    for _ in 0..<2 {
                        root.appear()
                        root.layoutSubtreeIfNeeded()
                        verifyLayout(root: root, bar: bar)
                        root.disappear()
                    }
                }
                if module == .combined, let directory = ProcessInfo.processInfo.environment["QUICK_ACTIONS_SCREENSHOTS"] {
                    root.layoutSubtreeIfNeeded()
                    guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else {
                        check(false, "Unable to capture AppKit rendering")
                        continue
                    }
                    root.cacheDisplay(in: root.bounds, to: bitmap)
                    let language = Bundle.main.preferredLocalizations.first ?? "en"
                    let path = URL(fileURLWithPath: directory).appendingPathComponent("\(language)-\(appearance.rawValue).png")
                    try bitmap.representation(using: .png, properties: [:])?.write(to: path)
                }
            }
        }
        print("QuickActions: \(checks - failures)/\(checks) checks passed (\(Bundle.main.preferredLocalizations.joined(separator: ",")))")
        exit(failures == 0 && sleepTestsPassed && lifecycleTestsPassed && systemTestsPassed && cpuRamWidgetTestsPassed && displayProfileTestsPassed && updaterSigningTestsPassed ? 0 : 1)
    }

    private static func verifyUnavailableButton() {
        var available = false
        var clicks = 0
        let item = QuickActionItem(id: "test", title: "Test", toolTip: "Test", iconName: "laptopcomputer",
                                   isAvailable: { available }, action: { _, completion in clicks += 1; completion(true) })
        let button = QuickActionButton(item: item)
        button.performClick(nil)
        check(!button.isEnabled && clicks == 0, "Unavailable action must be disabled and not run")
        available = true
        button.updateState()
        button.performClick(nil)
        check(button.isEnabled && clicks == 1, "Button becomes available after completion")
        available = false
        button.performClick(nil)
        check(clicks == 1, "Queued clicks must recheck availability before running")
    }

    private static func verifyCpuRamSelector() {
        let type = widget_t(rawValue: "cpu_ram")
        check(type == .cpuRam && type?.name() == localizedString("CPU and RAM widget"), "cpu_ram must be a selectable widget type with a localized name")
        let widget = widget_t.cpuRam.new(module: "CPU", config: configStub, defaultWidget: .mini)
        check(widget != nil, "cpu_ram must instantiate through the shared widget factory")
    }

    private static let configStub: NSDictionary = ["cpu_ram": ["Preview": ["CPU": "CPU: 43%", "RAM": "RAM: 13.2 GB"]]]

    private static func verifyWidgetBorder() {
        let borderKey = "widget_border"
        let colorKey = "widget_border_color"
        let previousBorder = Store.shared.bool(key: borderKey, defaultValue: false)
        let previousColor = Store.shared.string(key: colorKey, defaultValue: "")
        defer {
            Store.shared.set(key: borderKey, value: previousBorder)
            if previousColor.isEmpty {
                UserDefaults.standard.removeObject(forKey: colorKey)
            } else {
                Store.shared.set(key: colorKey, value: previousColor)
            }
        }
        
        Store.shared.set(key: borderKey, value: false)
        let widget = WidgetWrapper(.text, title: "BorderTest", frame: NSRect(x: 0, y: 0, width: 40, height: 22))
        check((widget.layer?.borderWidth ?? 0) == 0, "A fresh install must not draw a widget border")
        
        Store.shared.set(key: borderKey, value: true)
        Store.shared.set(key: colorKey, value: SColor.red.key)
        NotificationCenter.default.post(name: .widgetBorderChanged, object: nil)
        waitUntil { (widget.layer?.borderWidth ?? 0) == 1 }
        check((widget.layer?.borderWidth ?? 0) == 1, "Enabling the setting must draw the border")
        check(widget.layer?.borderColor == NSColor.red.cgColor, "The border must use the configured color")
        
        Store.shared.set(key: borderKey, value: false)
        NotificationCenter.default.post(name: .widgetBorderChanged, object: nil)
        waitUntil { (widget.layer?.borderWidth ?? 1) == 0 }
        check((widget.layer?.borderWidth ?? 1) == 0, "Disabling the setting must remove the border again")
    }

    private static func waitUntil(_ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !done() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private static func verifyToggleAppearance() {
        var active = false
        let item = QuickActionItem(id: "toggle", title: "Test toggle", toolTip: "Test help", iconName: "leaf.fill",
                                   isToggle: true, isEnabled: { active }, action: { _, completion in completion(true) })
        let button = QuickActionButton(item: item)
        let inactiveColor = button.layer?.backgroundColor
        active = true
        button.updateState()
        check(button.state == .on && button.layer?.backgroundColor != inactiveColor, "An active toggle must expose its state and highlight")
        check(button.accessibilityValue() as? NSNumber == 1, "VoiceOver must receive the active toggle value")
        active = false
        button.updateState()
        check(button.state == .off && button.accessibilityValue() as? NSNumber == 0, "VoiceOver must receive the inactive toggle value")
    }

    private static func verifyLayout(root: NSView, bar: QuickActionsView) {
        // A constraint-driven strip without an external size collapses to 32×0.
        check(abs(bar.frame.width - root.bounds.width) < 1 && abs(bar.frame.height - QuickActionsView.viewHeight) < 1,
              "Strip must retain the popup's frame-based size; got \(bar.frame)")
        check(!bar.hasAmbiguousLayout, "Strip must not have ambiguous layout")
        if let header = root.subviews.first(where: { $0 is HeaderView }),
           let scroll = root.subviews.first(where: { $0 is NSScrollView }) {
            check(abs(bar.frame.maxY - header.frame.minY) < 1 && bar.frame.minY >= scroll.frame.maxY,
                  "Strip must remain between the header and original content")
        }
        let buttons = descendants(bar).compactMap { $0 as? QuickActionButton }
        check(buttons.count == 6, "Exactly six buttons must survive repeated opening")
        for (index, button) in buttons.enumerated() {
            let rect = button.convert(button.bounds, to: bar)
            check(rect.width >= 36 && rect.height >= 24 && bar.bounds.contains(rect),
                  "Button \(index) must have a visible frame inside the strip; got \(rect)")
            check(descendants(button).compactMap { $0 as? NSTextField }.isEmpty, "Icon-only buttons must not squeeze text into the row")
            let item = QuickActionsManager.shared.actions[index]
            check(button.toolTip?.contains(item.title) == true && button.accessibilityLabel() == item.title,
                  "Each icon must retain its localized name in the tooltip and VoiceOver label")
            let icons = descendants(button).compactMap { $0 as? NSImageView }
            check(icons.count == 1 && (icons[0].image?.size.width ?? 0) > 0 && (icons[0].image?.size.height ?? 0) > 0,
                  "Every action must have a real, nonempty icon")
            if let icon = icons.first {
                // SF Symbols include transparent typographic padding outside their Auto Layout alignment rect.
                let iconRect = button.convert(icon.alignmentRect(forFrame: icon.frame), from: icon.superview)
                check(iconRect.width >= 14 && abs(iconRect.midX - button.bounds.midX) < 1 && button.bounds.contains(iconRect),
                      "Symbol content \(item.id) must be centered and unclipped: \(iconRect)")
            }
            let row = index / 3
            let column = index % 3
            if column > 0 {
                let previous = buttons[index - 1].convert(buttons[index - 1].bounds, to: bar)
                check(rect.minX >= previous.maxX + 4 && abs(rect.midY - previous.midY) < 1, "Buttons in the same row must not overlap: \(previous) vs \(rect)")
            }
            if row > 0 {
                let above = buttons[index - 3].convert(buttons[index - 3].bounds, to: bar)
                check(rect.maxY <= above.minY - 4 && abs(rect.midX - above.midX) < 1,
                      "Six buttons must form two stacked rows of three with aligned columns")
            }
            if index == 0 {
                check(rect.minY >= bar.bounds.minY && buttons[5].convert(buttons[5].bounds, to: bar).maxY <= bar.bounds.maxY,
                      "Both rows must fit inside the strip bounds")
            }
            // hitTest receives a point in the superview's coordinates, not in the button's bounds.
            for fraction: CGFloat in [0.15, 0.5, 0.85] {
                let point = button.convert(NSPoint(x: button.bounds.width * fraction, y: button.bounds.midY), to: root)
                let hit = root.hitTest(point)
                check(hit === button, "Button \(index) must own clicks across its surface; hit \(String(describing: hit.map { type(of: $0) }))")
            }
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: root)
            let count = clickedIDs.count
            (root.hitTest(point) as? QuickActionButton)?.performClick(nil)
            let expectedID = QuickActionsManager.shared.actions[index].id
            check(clickedIDs.count == count + 1 && clickedIDs.last == expectedID,
                  "Click must invoke only the intended action: \(expectedID)")
        }
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }
}
