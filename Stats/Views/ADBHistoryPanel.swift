import Cocoa

final class ADBHistoryPopoverController: NSObject {
    static let preferredWidth: CGFloat = 340
    private static let showDelay: TimeInterval = 0.3
    private static let hideDelay: TimeInterval = 0.3

    var onSubmenuEnter: (() -> Void)?
    var onSubmenuExit: (() -> Void)?

    private let popover = NSPopover()
    private var showWorkItem: DispatchWorkItem?
    private var hideWorkItem: DispatchWorkItem?

    var isVisible: Bool { self.popover.isShown }

    override init() {
        super.init()
        self.popover.behavior = .applicationDefined
        self.popover.animates = false
    }

    static func preferredEdge(rowFrame: NSRect, screenFrame: NSRect,
                              contentWidth: CGFloat = ADBHistoryPopoverController.preferredWidth) -> NSRectEdge {
        let rightSpace = screenFrame.maxX - rowFrame.maxX
        let leftSpace = rowFrame.minX - screenFrame.minX
        if rightSpace >= contentWidth + 12 { return .maxX }
        if leftSpace >= contentWidth + 12 { return .minX }
        return rightSpace >= leftSpace ? .maxX : .minX
    }

    func scheduleShow(history: ADBDeviceHistory, relativeTo row: NSView,
                      delay: TimeInterval = ADBHistoryPopoverController.showDelay) {
        self.hideWorkItem?.cancel()
        self.hideWorkItem = nil
        self.showWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self, weak row] in
            guard let self, let row else { return }
            self.show(history: history, relativeTo: row)
        }
        self.showWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func scheduleHide(delay: TimeInterval = ADBHistoryPopoverController.hideDelay) {
        self.showWorkItem?.cancel()
        self.showWorkItem = nil
        self.hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        self.hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func cancelPendingHide() {
        self.hideWorkItem?.cancel()
        self.hideWorkItem = nil
    }

    func hide() {
        self.showWorkItem?.cancel()
        self.showWorkItem = nil
        self.hideWorkItem?.cancel()
        self.hideWorkItem = nil
        self.popover.performClose(nil)
    }
}

private extension ADBHistoryPopoverController {
    func show(history: ADBDeviceHistory, relativeTo row: NSView) {
        guard row.window != nil else { return }
        self.hideWorkItem?.cancel()
        self.hideWorkItem = nil
        self.popover.performClose(nil)

        let panel = ADBHistoryPanelView(history: history)
        let controller = NSViewController()
        controller.view = panel
        self.popover.contentViewController = controller
        self.popover.contentSize = NSSize(width: Self.preferredWidth, height: panel.preferredContentHeight)
        panel.onEnter = { [weak self] in
            self?.cancelPendingHide()
            self?.onSubmenuEnter?()
        }
        panel.onExit = { [weak self] in
            self?.scheduleHide()
            self?.onSubmenuExit?()
        }

        guard let window = row.window, let screen = window.screen ?? NSScreen.main else { return }
        let rowFrame = row.convert(row.bounds, to: nil)
        let edge = Self.preferredEdge(rowFrame: rowFrame, screenFrame: screen.visibleFrame)
        self.popover.show(relativeTo: row.bounds, of: row, preferredEdge: edge)
    }
}

private final class ADBHistoryPanelView: NSVisualEffectView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    let preferredContentHeight: CGFloat
    private var trackingArea: NSTrackingArea?
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    init(history: ADBDeviceHistory) {
        let records = Array(history.records.prefix(10))
        let listHeight = CGFloat(max(records.count, 1)) * 22
        self.preferredContentHeight = 12 + 18 + 4 + 16 + 8 + listHeight + 12
        super.init(frame: NSRect(x: 0, y: 0, width: ADBHistoryPopoverController.preferredWidth,
                                 height: self.preferredContentHeight))

        self.material = .popover
        self.blendingMode = .behindWindow
        self.state = .active
        self.wantsLayer = true
        self.layer?.cornerRadius = 10

        let title = NSTextField(labelWithString: adbString("Connection history"))
        title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false

        let serial = NSTextField(labelWithString: history.serial)
        serial.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        serial.textColor = .secondaryLabelColor
        serial.lineBreakMode = .byTruncatingTail
        serial.translatesAutoresizingMaskIntoConstraints = false

        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 0
        list.translatesAutoresizingMaskIntoConstraints = false
        if records.isEmpty {
            let empty = self.eventLabel(adbString("No connection history"), active: false)
            list.addArrangedSubview(empty)
        } else {
            for record in records {
                list.addArrangedSubview(self.eventLabel(self.eventText(record), active: record.isActive))
            }
        }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = list

        self.addSubview(title)
        self.addSubview(serial)
        self.addSubview(scroll)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: self.leadingAnchor, constant: 12),
            title.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -12),
            title.topAnchor.constraint(equalTo: self.topAnchor, constant: 12),
            serial.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            serial.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            serial.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: serial.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -12),
            list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            list.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            list.topAnchor.constraint(equalTo: scroll.contentView.topAnchor)
        ])
        self.setAccessibilityLabel(adbString("Connection history"))
        self.setAccessibilityHelp(history.serial)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea = self.trackingArea { self.removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited], owner: self)
        self.trackingArea = area
        self.addTrackingArea(area)
    }

    @objc override func mouseEntered(with event: NSEvent) { self.onEnter?() }
    @objc override func mouseExited(with event: NSEvent) { self.onExit?() }

    private func eventLabel(_ text: String, active: Bool) -> NSTextField {
        let label = NSTextField(labelWithString: "\(active ? "●" : "○") \(text)")
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = active ? .systemGreen : .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = text
        label.identifier = NSUserInterfaceItemIdentifier("adb-history-event")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return label
    }

    private func eventText(_ record: ADBConnectionRecord) -> String {
        let connected = self.dateFormatter.string(from: record.connectedAt)
        if let disconnected = record.disconnectedAt {
            let left = self.dateFormatter.string(from: disconnected)
            return "\(adbString("Connected")) \(connected) → \(adbString("Left")) \(left)"
        }
        return "\(adbString("Connected")) \(connected) → \(adbString("Now"))"
    }
}
