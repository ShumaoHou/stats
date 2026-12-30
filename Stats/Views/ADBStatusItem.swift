import Cocoa
import Kit

extension Notification.Name {
    static let adbMonitoringChanged = Notification.Name("adbMonitoringChanged")
}

func adbString(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: "ADB")
}

private final class ADBPanelView: NSVisualEffectView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea = self.trackingArea {
            self.removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited], owner: self)
        self.trackingArea = area
        self.addTrackingArea(area)
    }

    func removeHoverTracking() {
        if let trackingArea = self.trackingArea {
            self.removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
    }

    @objc override func mouseEntered(with event: NSEvent) { self.onEnter?() }
    @objc override func mouseExited(with event: NSEvent) { self.onExit?() }
}

final class ADBStatusItem: NSObject {
    private static let panelWidth: CGFloat = 480
    private static let rowWidth: CGFloat = 448
    private static let headerHeight: CGFloat = 48
    private static let footerHeight: CGFloat = 52
    private static let errorHeight: CGFloat = 28
    private static let rowHeight: CGFloat = 33
    private static let maxVisibleRows = 8

    private let popover = NSPopover()
    private let historyPopover = ADBHistoryPopoverController()
    private let panel = ADBPanelView()
    private let toast = ADBToast()
    private let rows = NSStackView()
    private let errorLabel = ADBLabel()
    private var item: NSStatusItem?
    private var button: NSStatusBarButton?
    private var buttonTrackingArea: NSTrackingArea?
    private var monitor: ADBMonitor?
    private var closeWorkItem: DispatchWorkItem?
    private var renderedDevices: [ADBDevice]?
    private var renderedHistory: [ADBDeviceHistory]?
    private var renderedError: ADBClientError?
    private var listHeightConstraint: NSLayoutConstraint?
    var disconnectExecutor: (String, @escaping (Result<Void, Error>) -> Void) -> Void = ADBStatusItem.runDisconnect
    private lazy var idleIcon = NSImage(systemSymbolName: "cable.connector", accessibilityDescription: adbString("ADB monitoring"))
    private lazy var activeIcon = self.idleIcon?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemGreen]))

    override init() {
        super.init()
        self.historyPopover.onSubmenuEnter = { [weak self] in self?.cancelClose() }
        self.historyPopover.onSubmenuExit = { [weak self] in self?.scheduleClose() }
        self.configurePanel()
    }

    func start() {
        guard self.monitor == nil else { return }
        let monitor = ADBMonitor(executable: ADBEnvironment().locate(), historyStore: .shared)
        self.monitor = monitor
        monitor.onChange = { [weak self] state in
            guard let self = self, self.monitor === monitor else { return }
            self.render(state)
        }
        self.installStatusItem()
        self.render(monitor.state)
        monitor.start()
    }

    func stop() {
        self.monitor?.onChange = nil
        self.monitor?.stop()
        self.monitor = nil
        self.closeWorkItem?.cancel()
        self.closeWorkItem = nil
        self.popover.performClose(nil)
        self.historyPopover.hide()
        self.toast.dismiss()
        self.renderedDevices = nil
        self.renderedHistory = nil
        self.renderedError = nil
        self.errorLabel.isHidden = true
        self.errorLabel.stringValue = ""
        self.buttonTrackingArea.map { self.button?.removeTrackingArea($0) }
        self.buttonTrackingArea = nil
        self.panel.removeHoverTracking()
        if let item = self.item {
            NSStatusBar.system.removeStatusItem(item)
        }
        self.item = nil
        self.button = nil
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let button = item.button!
        button.image = self.idleIcon
        button.imagePosition = .imageLeading
        button.imageScaling = .scaleProportionallyDown
        button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        button.title = " 0"
        button.toolTip = adbString("ADB monitoring")
        button.setButtonType(.momentaryChange)
        button.target = self
        button.action = #selector(self.refresh)
        self.item = item
        self.button = button
        self.installButtonTracking()
    }

    private func installButtonTracking() {
        guard let button = self.button else { return }
        self.buttonTrackingArea.map { button.removeTrackingArea($0) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited], owner: self)
        self.buttonTrackingArea = area
        button.addTrackingArea(area)
    }

    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) { self.showPopover() }
    @objc(mouseExited:) func mouseExited(with event: NSEvent) { self.scheduleClose() }

    private func configurePanel() {
        self.panel.material = .popover
        self.panel.blendingMode = .behindWindow
        self.panel.state = .active
        self.panel.wantsLayer = true
        self.panel.layer?.cornerRadius = 10
        self.panel.frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.headerHeight + Self.rowHeight + Self.footerHeight)
        NSLayoutConstraint.activate([
            self.panel.widthAnchor.constraint(equalToConstant: Self.panelWidth)
        ])
        self.panel.onEnter = { [weak self] in self?.cancelClose() }
        self.panel.onExit = { [weak self] in self?.scheduleClose() }

        let header = NSStackView()
        header.orientation = .horizontal
        header.spacing = 12
        let title = ADBLabel()
        title.stringValue = adbString("ADB devices")
        title.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        header.addArrangedSubview(title)
        header.addArrangedSubview(NSView())
        let refresh = NSButton(title: localizedString("Refresh"), target: self, action: #selector(self.refresh))
        refresh.bezelStyle = .rounded
        refresh.controlSize = .small
        header.addArrangedSubview(refresh)

        self.rows.orientation = .vertical
        self.rows.spacing = 0
        self.rows.alignment = .leading

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let document = ADBDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        self.rows.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(self.rows)
        scroll.documentView = document

        self.errorLabel.font = NSFont.systemFont(ofSize: 11)
        self.errorLabel.textColor = .systemOrange
        self.errorLabel.maximumNumberOfLines = 1
        self.errorLabel.lineBreakMode = .byTruncatingTail
        self.errorLabel.isHidden = true

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.spacing = 12
        footer.addArrangedSubview(NSView())
        let settings = NSButton(title: localizedString("Settings"), target: self, action: #selector(self.openSettings))
        settings.bezelStyle = .rounded
        settings.controlSize = .small
        footer.addArrangedSubview(settings)

        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 0
        content.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        content.addArrangedSubview(header)
        content.addArrangedSubview(self.errorLabel)
        content.addArrangedSubview(scroll)
        content.addArrangedSubview(footer)
        self.panel.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        let listHeight = scroll.heightAnchor.constraint(equalToConstant: Self.rowHeight)
        self.listHeightConstraint = listHeight
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: self.panel.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: self.panel.trailingAnchor),
            content.topAnchor.constraint(equalTo: self.panel.topAnchor),
            content.bottomAnchor.constraint(equalTo: self.panel.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -32),
            header.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            header.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            self.errorLabel.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            self.errorLabel.heightAnchor.constraint(equalToConstant: Self.errorHeight),
            footer.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            footer.heightAnchor.constraint(equalToConstant: Self.footerHeight),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.heightAnchor.constraint(equalTo: self.rows.heightAnchor),
            self.rows.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            self.rows.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            self.rows.topAnchor.constraint(equalTo: document.topAnchor),
            self.rows.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor),
            listHeight
        ])

        let controller = NSViewController()
        controller.view = self.panel
        self.popover.contentViewController = controller
        self.popover.contentSize = NSSize(width: Self.panelWidth, height: Self.headerHeight + Self.rowHeight + Self.footerHeight)
        self.popover.behavior = .applicationDefined
        self.popover.animates = false
    }

    func render(_ state: ADBMonitorState) {
        self.button?.title = " \(state.onlineCount)"
        self.button?.toolTip = "\(adbString("ADB devices")): \(state.onlineCount)"
        self.button?.image = state.devices.isEmpty ? self.idleIcon : self.activeIcon
        self.updateError(state.error)
        self.updateSize(state)

        guard self.renderedHistory != state.history || self.renderedDevices != state.devices else { return }
        self.renderedHistory = state.history
        self.renderedDevices = state.devices
        self.historyPopover.hide()
        self.rows.arrangedSubviews.forEach { self.rows.removeArrangedSubview($0); $0.removeFromSuperview() }
        if state.history.isEmpty {
            self.rows.addArrangedSubview(self.emptyRow())
        } else {
            let current = Dictionary(uniqueKeysWithValues: state.devices.map { ($0.serial, $0) })
            for history in state.history {
                self.rows.addArrangedSubview(self.historyRow(history, currentDevice: current[history.serial]))
            }
        }
    }

    private func updateSize(_ state: ADBMonitorState) {
        let visibleRows = min(max(state.history.count, 1), Self.maxVisibleRows)
        let listHeight = CGFloat(visibleRows) * Self.rowHeight
        self.listHeightConstraint?.constant = listHeight
        let errorHeight = state.error == nil ? 0 : Self.errorHeight
        self.popover.contentSize = NSSize(width: Self.panelWidth, height: Self.headerHeight + errorHeight + listHeight + Self.footerHeight)
    }

    private func updateError(_ error: ADBClientError?) {
        guard self.renderedError != error else { return }
        self.renderedError = error
        self.errorLabel.isHidden = error == nil
        self.errorLabel.stringValue = error.map(self.errorText) ?? ""
    }

    private func errorText(_ error: ADBClientError) -> String {
        switch error {
        case .executableNotFound:
            return adbString("adb was not found. Add it to PATH or set ADB_PATH.")
        case .commandFailed:
            return adbString("Refresh failed. Showing the last device list.")
        case .timedOut:
            return adbString("Refresh timed out. Showing the last device list.")
        case .cancelled:
            return ""
        }
    }

    func deviceRow(_ device: ADBDevice) -> NSView {
        self.makeDeviceRow(
            serial: device.serial,
            model: device.model ?? adbString("Unknown model"),
            stateText: self.stateText(device),
            stateColor: device.isOnline ? .systemGreen : .secondaryLabelColor,
            isOnline: device.isOnline
        )
    }

    private func historyRow(_ history: ADBDeviceHistory, currentDevice: ADBDevice?) -> NSView {
        let stateText: String
        let stateColor: NSColor
        if let device = currentDevice {
            stateText = self.stateText(device)
            stateColor = device.isOnline ? .systemGreen : .secondaryLabelColor
        } else {
            stateText = adbString("Disconnected")
            stateColor = .secondaryLabelColor
        }
        return self.makeDeviceRow(
            serial: history.serial,
            model: history.model ?? adbString("Unknown model"),
            stateText: stateText,
            stateColor: stateColor,
            isOnline: currentDevice?.isOnline ?? false,
            history: history
        )
    }

    private func makeDeviceRow(serial serialText: String, model modelText: String,
                               stateText stateText: String, stateColor: NSColor, isOnline: Bool,
                               history: ADBDeviceHistory? = nil) -> NSView {
        let row = self.makeRow()
        row.setOnline(isOnline)
        if let history {
            row.onHoverChanged = { [weak self, weak row] hovered in
                guard let self, let row else { return }
                if hovered {
                    self.historyPopover.scheduleShow(history: history, relativeTo: row)
                } else {
                    self.historyPopover.scheduleHide()
                }
            }
        }
        let serial = ADBLabel()
        serial.stringValue = serialText
        serial.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        serial.textColor = .secondaryLabelColor
        serial.lineBreakMode = .byTruncatingTail
        serial.alignment = .left
        serial.widthAnchor.constraint(equalToConstant: 140).isActive = true

        let copy = ADBCopyButton(serial: serialText)
        copy.onCopy = { [weak self] in
            guard let self else { return }
            self.toast.show(adbString("Copied SN"), in: self.panel, bottomOffset: Self.footerHeight + 8)
        }

        let model = ADBLabel()
        model.stringValue = modelText
        model.font = NSFont.systemFont(ofSize: 11)
        model.lineBreakMode = .byTruncatingTail
        model.alignment = .left
        model.setContentHuggingPriority(.defaultLow, for: .horizontal)
        model.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let state = ADBLabel()
        state.stringValue = "\(isOnline ? "●" : "○") \(stateText)"
        state.font = NSFont.systemFont(ofSize: 11)
        state.textColor = stateColor
        state.lineBreakMode = .byTruncatingTail
        state.alignment = .right
        state.widthAnchor.constraint(equalToConstant: 92).isActive = true

        let disconnectView: NSView
        if Self.isWirelessSerial(serialText) {
            let button = ADBDisconnectButton(serial: serialText)
            button.onDisconnect = { [weak self, weak button] in
                self?.disconnect(serial: serialText, button: button)
            }
            disconnectView = button
        } else {
            let placeholder = NSView()
            placeholder.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                placeholder.widthAnchor.constraint(equalToConstant: 22),
                placeholder.heightAnchor.constraint(equalToConstant: 22)
            ])
            disconnectView = placeholder
        }

        let tooltip = "\(serialText)\n\(modelText)\n\(stateText)"
        row.addArrangedSubview(copy)
        row.addArrangedSubview(serial)
        row.addArrangedSubview(model)
        row.addArrangedSubview(disconnectView)
        row.addArrangedSubview(state)
        row.toolTip = tooltip
        serial.toolTip = serialText
        model.toolTip = modelText
        state.toolTip = stateText
        return row
    }

    private func emptyRow() -> NSView {
        let row = self.makeRow()
        let empty = ADBLabel()
        empty.stringValue = adbString("No ADB devices")
        empty.textColor = .secondaryLabelColor
        row.addArrangedSubview(empty)
        return row
    }

    private func makeRow() -> ADBDeviceRowView {
        let row = ADBDeviceRowView()
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = 8
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(separator)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: Self.rowWidth),
            row.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            separator.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1)
        ])
        return row
    }

    private func stateText(_ device: ADBDevice) -> String {
        switch device.state {
        case .online: return adbString("Online")
        case .offline: return adbString("Offline")
        case .unauthorized: return adbString("Unauthorized")
        case .other(let value): return value
        }
    }

    static func isWirelessSerial(_ serial: String) -> Bool {
        guard let colon = serial.lastIndex(of: ":") else { return false }
        let port = serial[serial.index(after: colon)...]
        return !port.isEmpty && port.allSatisfy(\.isNumber)
    }

    static func runDisconnect(serial: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let executable = ADBEnvironment().locate() else {
            DispatchQueue.main.async {
                completion(.failure(NSError(
                    domain: "ADB", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: adbString("adb was not found. Add it to PATH or set ADB_PATH.")]
                )))
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: executable)
            task.arguments = ["disconnect", serial]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = pipe
            do {
                try task.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    if task.terminationStatus == 0 && !output.lowercased().contains("error:") {
                        completion(.success(()))
                    } else {
                        completion(.failure(NSError(
                            domain: "ADB", code: Int(task.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: output.isEmpty ? adbString("Disconnect failed") : output]
                        )))
                    }
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private func disconnect(serial: String, button: NSButton?) {
        button?.isEnabled = false
        self.disconnectExecutor(serial) { [weak self, weak button] result in
            guard let self else { return }
            button?.isEnabled = true
            switch result {
            case .success:
                self.toast.show(adbString("ADB disconnected"), in: self.panel, bottomOffset: Self.footerHeight + 8)
                self.monitor?.refresh()
            case .failure:
                self.toast.show(adbString("Disconnect failed"), in: self.panel, bottomOffset: Self.footerHeight + 8)
            }
        }
    }

    private func showPopover() {
        self.cancelClose()
        guard let button = self.button, self.popover.isShown == false else { return }
        self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        self.panel.updateTrackingAreas()
    }

    private func scheduleClose() {
        self.cancelClose()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.monitor != nil else { return }
            self.historyPopover.hide()
            self.popover.performClose(nil)
        }
        self.closeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func cancelClose() {
        self.closeWorkItem?.cancel()
        self.closeWorkItem = nil
    }

    @objc private func refresh() {
        self.monitor?.refresh()
    }

    @objc private func openSettings() {
        self.historyPopover.hide()
        self.popover.performClose(nil)
        NotificationCenter.default.post(name: .toggleSettings, object: nil, userInfo: ["module": "Settings"])
    }
}

private final class ADBDocumentView: NSView {
    override var isFlipped: Bool { true }
}

final class ADBDeviceRowView: NSStackView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    private var isOnlineStatus = false
    private var hasStatusBackground = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.updateTrackingAreas()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setOnline(_ online: Bool) {
        self.isOnlineStatus = online
        self.hasStatusBackground = true
        self.applyStatusBackground()
    }

    private func applyStatusBackground() {
        self.wantsLayer = true
        self.layer?.backgroundColor = Self.backgroundColor(isOnline: self.isOnlineStatus, isDark: self.isDarkAppearance).cgColor
    }

    private var isDarkAppearance: Bool {
        switch self.effectiveAppearance.name {
        case .darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark:
            return true
        default:
            return false
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if self.hasStatusBackground {
            self.applyStatusBackground()
        }
    }

    static func backgroundColor(isOnline: Bool, isDark: Bool) -> NSColor {
        if isOnline {
            return NSColor.systemGreen.withAlphaComponent(isDark ? 0.22 : 0.14)
        }
        return NSColor.systemGray.withAlphaComponent(isDark ? 0.24 : 0.14)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea = self.trackingArea { self.removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited], owner: self)
        self.trackingArea = area
        self.addTrackingArea(area)
    }

    @objc override func mouseEntered(with event: NSEvent) { self.onHoverChanged?(true) }
    @objc override func mouseExited(with event: NSEvent) { self.onHoverChanged?(false) }
}

final class ADBCopyButton: NSButton {
    @objc dynamic var pasteboard: NSPasteboard = .general
    var onCopy: (() -> Void)?
    private let serial: String

    init(serial: String) {
        self.serial = serial
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))

        self.title = ""
        self.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .regular))
        self.imagePosition = .imageOnly
        self.bezelStyle = .rounded
        self.controlSize = .small
        self.toolTip = "\(adbString("Copy SN")): \(serial)"
        self.setAccessibilityLabel(adbString("Copy SN"))
        self.setAccessibilityHelp("\(adbString("Copy SN")): \(serial)")
        self.target = self
        self.action = #selector(self.copySerial)
        NSLayoutConstraint.activate([
            self.widthAnchor.constraint(equalToConstant: 22),
            self.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func copySerial(_ sender: NSButton) {
        guard !self.serial.isEmpty else { return }
        self.pasteboard.clearContents()
        if self.pasteboard.setString(self.serial, forType: .string) {
            self.onCopy?()
        }
    }
}

final class ADBDisconnectButton: NSButton {
    var onDisconnect: (() -> Void)?
    private let serial: String

    init(serial: String) {
        self.serial = serial
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))

        self.title = ""
        self.image = NSImage(systemSymbolName: "wifi.slash", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .regular))
        self.imagePosition = .imageOnly
        self.bezelStyle = .rounded
        self.controlSize = .small
        self.toolTip = "\(adbString("Disconnect")): \(serial)"
        self.setAccessibilityLabel(adbString("Disconnect"))
        self.setAccessibilityHelp("\(adbString("Disconnect")): \(serial)")
        self.target = self
        self.action = #selector(self.disconnectClicked)
        NSLayoutConstraint.activate([
            self.widthAnchor.constraint(equalToConstant: 22),
            self.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func disconnectClicked() {
        self.onDisconnect?()
    }
}

final class ADBToast {
    private let duration: TimeInterval
    private var view: NSView?
    private var workItem: DispatchWorkItem?

    init(duration: TimeInterval = 1.2) {
        self.duration = duration
    }

    func show(_ message: String, in parent: NSView, bottomOffset: CGFloat) {
        self.dismiss()
        let toast = ADBToastView(message: message)
        let width = min(toast.intrinsicContentSize.width, max(1, parent.bounds.width - 32))
        toast.frame = NSRect(
            x: (parent.bounds.width - width) / 2,
            y: parent.bounds.height - bottomOffset - 26,
            width: width,
            height: 26
        )
        parent.addSubview(toast)
        toast.alphaValue = 0
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            toast.animator().alphaValue = 1
        })
        self.view = toast
        let work = DispatchWorkItem { [weak self, weak toast] in
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.2
                toast?.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                toast?.removeFromSuperview()
                if self?.view === toast { self?.view = nil }
            })
        }
        self.workItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + self.duration, execute: work)
    }

    func dismiss() {
        self.workItem?.cancel()
        self.workItem = nil
        self.view?.removeFromSuperview()
        self.view = nil
    }
}

private final class ADBToastView: NSVisualEffectView {
    private let label: NSTextField

    init(message: String) {
        self.label = NSTextField(labelWithString: message)
        super.init(frame: .zero)
        self.material = .popover
        self.blendingMode = .withinWindow
        self.state = .active
        self.wantsLayer = true
        self.layer?.cornerRadius = 8

        self.label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        self.label.textColor = .labelColor
        self.label.alignment = .center
        self.label.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.label)
        NSLayoutConstraint.activate([
            self.label.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.label.centerYAnchor.constraint(equalTo: self.centerYAnchor),
            self.label.leadingAnchor.constraint(greaterThanOrEqualTo: self.leadingAnchor, constant: 10),
            self.label.trailingAnchor.constraint(lessThanOrEqualTo: self.trailingAnchor, constant: -10)
        ])
    }

    override var intrinsicContentSize: NSSize {
        let size = self.label.intrinsicContentSize
        return NSSize(width: ceil(size.width) + 20, height: 26)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class ADBLabel: NSTextField {
    init() {
        super.init(frame: .zero)
        self.isEditable = false
        self.isBezeled = false
        self.drawsBackground = false
        self.font = NSFont.systemFont(ofSize: 12)
        self.lineBreakMode = .byTruncatingTail
        self.maximumNumberOfLines = 1
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
