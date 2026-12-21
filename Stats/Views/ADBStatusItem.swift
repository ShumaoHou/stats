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
        let area = NSTrackingArea(rect: self.bounds, options: [.activeAlways, .mouseEnteredAndExited], owner: self)
        self.trackingArea = area
        self.addTrackingArea(area)
    }

    func removeHoverTracking() {
        if let trackingArea = self.trackingArea {
            self.removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
    }

    override func mouseEntered(with event: NSEvent) { self.onEnter?() }
    override func mouseExited(with event: NSEvent) { self.onExit?() }
}

final class ADBStatusItem: NSObject {
    private let popover = NSPopover()
    private let panel = ADBPanelView()
    private let rows = NSStackView()
    private let emptyLabel = ADBLabel()
    private let errorLabel = ADBLabel()
    private var item: NSStatusItem?
    private var button: NSStatusBarButton?
    private var buttonTrackingArea: NSTrackingArea?
    private var monitor: ADBMonitor?
    private var closeWorkItem: DispatchWorkItem?
    private var renderedDevices: [ADBDevice]?
    private var renderedError: ADBClientError?

    override init() {
        super.init()
        self.configurePanel()
    }

    func start() {
        guard self.monitor == nil else { return }
        let monitor = ADBMonitor()
        self.monitor = monitor
        monitor.onChange = { [weak self] state in
            guard let self = self, self.monitor === monitor else { return }
            self.render(state)
        }
        self.render(monitor.state)
        self.installStatusItem()
        monitor.start()
    }

    func stop() {
        self.monitor?.onChange = nil
        self.monitor?.stop()
        self.monitor = nil
        self.closeWorkItem?.cancel()
        self.closeWorkItem = nil
        self.popover.performClose(nil)
        self.renderedDevices = nil
        self.renderedError = nil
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
        button.image = NSImage(systemSymbolName: "cable.connector", accessibilityDescription: adbString("ADB monitoring"))
        button.imagePosition = .imageLeading
        button.imageScaling = .scaleProportionallyDown
        button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        button.title = " 0"
        button.toolTip = adbString("ADB monitoring")
        button.setButtonType(.momentaryChange)
        button.target = self
        button.action = #selector(self.togglePopover)
        self.item = item
        self.button = button
        self.installButtonTracking()
    }

    private func installButtonTracking() {
        guard let button = self.button else { return }
        self.buttonTrackingArea.map { button.removeTrackingArea($0) }
        let area = NSTrackingArea(rect: button.bounds, options: [.activeAlways, .mouseEnteredAndExited], owner: self)
        self.buttonTrackingArea = area
        button.addTrackingArea(area)
    }

    func mouseEntered(with event: NSEvent) { self.showPopover() }
    func mouseExited(with event: NSEvent) { self.scheduleClose() }

    private func configurePanel() {
        self.panel.material = .popover
        self.panel.blendingMode = .behindWindow
        self.panel.state = .active
        self.panel.wantsLayer = true
        self.panel.layer?.cornerRadius = 10
        self.panel.frame = NSRect(x: 0, y: 0, width: 440, height: 360)
        NSLayoutConstraint.activate([
            self.panel.widthAnchor.constraint(equalToConstant: 440),
            self.panel.heightAnchor.constraint(equalToConstant: 360)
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

        self.emptyLabel.stringValue = adbString("No ADB devices")
        self.emptyLabel.alignment = .center
        self.emptyLabel.textColor = .secondaryLabelColor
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
        self.errorLabel.maximumNumberOfLines = 3
        self.errorLabel.lineBreakMode = .byWordWrapping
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
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        content.addArrangedSubview(header)
        content.addArrangedSubview(self.errorLabel)
        content.addArrangedSubview(scroll)
        content.addArrangedSubview(self.emptyLabel)
        content.addArrangedSubview(footer)
        self.panel.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: self.panel.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: self.panel.trailingAnchor),
            content.topAnchor.constraint(equalTo: self.panel.topAnchor),
            content.bottomAnchor.constraint(equalTo: self.panel.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -32),
            header.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            self.errorLabel.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            self.emptyLabel.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            footer.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor),
            document.heightAnchor.constraint(equalTo: self.rows.heightAnchor),
            self.rows.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            self.rows.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            self.rows.topAnchor.constraint(equalTo: document.topAnchor),
            self.rows.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80)
        ])
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let controller = NSViewController()
        controller.view = self.panel
        self.popover.contentViewController = controller
        self.popover.contentSize = NSSize(width: 440, height: 360)
        self.popover.behavior = .transient
        self.popover.animates = false
    }

    private func render(_ state: ADBMonitorState) {
        self.button?.title = " \(state.onlineCount)"
        self.installButtonTracking()
        DispatchQueue.main.async { [weak self] in self?.installButtonTracking() }
        self.button?.toolTip = "\(adbString("ADB devices")): \(state.onlineCount)"
        self.updateError(state.error)

        guard self.renderedDevices != state.devices else { return }
        self.renderedDevices = state.devices
        self.rows.arrangedSubviews.forEach { self.rows.removeArrangedSubview($0); $0.removeFromSuperview() }
        for device in state.devices {
            self.rows.addArrangedSubview(self.deviceRow(device))
        }
        self.emptyLabel.isHidden = !state.devices.isEmpty
    }

    private func updateError(_ error: ADBClientError?) {
        guard self.renderedError != error else { return }
        self.renderedError = error
        self.errorLabel.isHidden = error == nil
        self.errorLabel.stringValue = error.map(self.errorText) ?? ""
        if case .executableNotFound? = error {
            self.emptyLabel.stringValue = adbString("No ADB devices")
        } else if self.renderedDevices?.isEmpty == true {
            self.emptyLabel.stringValue = adbString("No ADB devices")
        }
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

    private func deviceRow(_ device: ADBDevice) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)

        let serial = ADBLabel()
        serial.stringValue = device.serial
        serial.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        serial.textColor = .secondaryLabelColor
        serial.lineBreakMode = .byTruncatingTail
        serial.widthAnchor.constraint(equalToConstant: 142).isActive = true

        let model = ADBLabel()
        model.stringValue = device.model ?? adbString("Unknown model")
        model.lineBreakMode = .byTruncatingTail
        model.setContentHuggingPriority(.defaultLow, for: .horizontal)
        model.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let state = ADBLabel()
        state.stringValue = "\(device.isOnline ? "●" : "○") \(self.stateText(device))"
        state.textColor = device.isOnline ? .systemGreen : .secondaryLabelColor
        state.lineBreakMode = .byTruncatingTail
        state.alignment = .right
        state.widthAnchor.constraint(equalToConstant: 104).isActive = true

        let tooltip = "\(device.serial)\n\(device.model ?? adbString("Unknown model"))\n\(self.stateText(device))"
        row.addArrangedSubview(serial)
        row.addArrangedSubview(model)
        row.addArrangedSubview(state)
        row.toolTip = tooltip
        serial.toolTip = device.serial
        model.toolTip = device.model ?? adbString("Unknown model")
        state.toolTip = self.stateText(device)
        row.widthAnchor.constraint(equalTo: self.rows.widthAnchor).isActive = true
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true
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

    private func showPopover() {
        self.cancelClose()
        guard let button = self.button, self.popover.isShown == false else { return }
        self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        self.panel.updateTrackingAreas()
    }

    @objc private func togglePopover() {
        if self.popover.isShown {
            self.popover.performClose(nil)
        } else {
            self.showPopover()
        }
    }

    private func scheduleClose() {
        self.cancelClose()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.monitor != nil else { return }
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
        self.popover.performClose(nil)
        NotificationCenter.default.post(name: .toggleSettings, object: nil, userInfo: ["module": "Settings"])
    }
}

private final class ADBDocumentView: NSView {
    override var isFlipped: Bool { true }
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
