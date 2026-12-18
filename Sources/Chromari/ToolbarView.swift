import AppKit

/// Circular toolbar button (Chrome Refresh style ink-drop highlight).
@MainActor
final class ToolbarButton: NSView {
    var iconName: String? { didSet { needsDisplay = true } }
    var image: NSImage? { didSet { needsDisplay = true } }
    var iconSize: CGFloat = Metrics.toolbarIconSize
    var isEnabled = true { didSet { if oldValue != isEnabled { needsDisplay = true } } }
    var isActive = false { didSet { needsDisplay = true } }
    var badge: String? { didSet { needsDisplay = true } }
    var progress: Double? { didSet { needsDisplay = true } }   // download ring (0…1)
    var tint: NSColor?
    var onClick: ((NSEvent) -> Void)?
    var menuProvider: (() -> NSMenu?)?
    var longPressMenu = false
    var paletteProvider: () -> Palette = { .light }
    var toolTipText: String? { didSet { toolTip = toolTipText } }

    private var hovering = false
    private var pressed = false
    private var longPressTimer: Timer?
    private var menuShown = false
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    convenience init(icon: String) {
        self.init(frame: NSRect(x: 0, y: 0, width: Metrics.toolbarButtonSize, height: Metrics.toolbarButtonSize))
        iconName = icon
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(tracking!)
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let p = paletteProvider()
        let circle = NSBezierPath(ovalIn: bounds)
        if isEnabled && (pressed || isActive) {
            p.pressedFill.setFill(); circle.fill()
        } else if isEnabled && hovering {
            p.hoverFill.setFill(); circle.fill()
        }
        let s = iconSize
        let r = CGRect(x: (bounds.width - s) / 2, y: (bounds.height - s) / 2, width: s, height: s)
        let dim = !(window?.isMainWindow ?? true) && !(window is NSPanel)
        if dim { NSGraphicsContext.current?.cgContext.setAlpha(Palette.inactiveContentAlpha) }
        if let image {
            image.draw(in: r, from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.4, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        } else if let iconName {
            Icon.draw(iconName, in: r, color: isEnabled ? (tint ?? p.icon) : p.iconDisabled)
        }
        if let progress {
            let ring = NSBezierPath()
            let c = NSPoint(x: bounds.midX, y: bounds.midY)
            ring.appendArc(withCenter: c, radius: 13, startAngle: -90, endAngle: -90 + 360 * CGFloat(max(0.02, min(1, progress))), clockwise: false)
            ring.lineWidth = 2
            p.accent.setStroke()
            ring.stroke()
        }
        if let badge, !badge.isEmpty {
            let font = NSFont.systemFont(ofSize: 9, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: p.badgeText]
            let sz = (badge as NSString).size(withAttributes: attrs)
            let w = max(14, sz.width + 6)
            let br = CGRect(x: bounds.maxX - w - 2, y: bounds.maxY - 14 - 4, width: w, height: 14)
            p.badgeBg.setFill()
            NSBezierPath(roundedRect: br, radius: 7).fill()
            (badge as NSString).draw(at: NSPoint(x: br.midX - sz.width / 2, y: br.midY - sz.height / 2), withAttributes: attrs)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        menuShown = false
        needsDisplay = true
        if longPressMenu, menuProvider != nil {
            longPressTimer = scheduleTimer(0.45) { [weak self] in self?.showMenu() }
        }
    }

    override func mouseUp(with event: NSEvent) {
        longPressTimer?.invalidate(); longPressTimer = nil
        let wasPressed = pressed
        pressed = false
        needsDisplay = true
        guard isEnabled, wasPressed, !menuShown, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if menuProvider != nil { showMenu() } else { super.rightMouseDown(with: event) }
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, isEnabled { onClick?(event) }
    }

    private func showMenu() {
        guard let menu = menuProvider?() else { return }
        menuShown = true
        pressed = false
        needsDisplay = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + 4), in: self)
    }
}

/// Thin vertical divider used between toolbar groups.
@MainActor
final class ToolbarDivider: NSView {
    var paletteProvider: () -> Palette = { .light }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        paletteProvider().toolbarDivider.setFill()
        NSBezierPath(roundedRect: bounds, radius: 1).fill()
    }
}

/// Row 2: back / forward / reload, omnibox, extensions, avatar, app menu.
@MainActor
final class ToolbarView: NSView {
    weak var controller: BrowserWindowController? { didSet { omnibox.controller = controller } }
    let back = ToolbarButton(icon: Icon.back)
    let forward = ToolbarButton(icon: Icon.forward)
    let reload = ToolbarButton(icon: Icon.reload)
    let home = ToolbarButton(icon: "navigate_home_chrome_refresh_old")
    let omnibox = OmniboxView(frame: .zero)
    let extensionsButton = ToolbarButton(icon: Icon.extensions)
    let divider = ToolbarDivider()
    let downloadButton = ToolbarButton(icon: Icon.download)
    let mediaButton = ToolbarButton(icon: Icon.media)
    let avatarButton = ToolbarButton(icon: Icon.account)
    let menuButton = ToolbarButton(icon: Icon.menu)
    private(set) var extensionActionButtons: [ToolbarButton] = []
    var isPopupMode = false { didSet { needsLayout = true } }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for b in [back, forward, reload, home, extensionsButton, downloadButton, mediaButton, avatarButton, menuButton] {
            b.paletteProvider = { [weak self] in self?.controller?.palette ?? .light }
            addSubview(b)
        }
        divider.paletteProvider = { [weak self] in self?.controller?.palette ?? .light }
        addSubview(divider)
        addSubview(omnibox)
        back.longPressMenu = true
        forward.longPressMenu = true
        back.toolTipText = "Click to go back, hold to see history"
        forward.toolTipText = "Click to go forward, hold to see history"
        reload.toolTipText = "Reload this page"
        home.toolTipText = "Open the home page"
        extensionsButton.toolTipText = "Extensions"
        downloadButton.toolTipText = "Downloads"
        mediaButton.toolTipText = "Control your music, videos, and more"
        menuButton.toolTipText = "Customize and control Chromari"
        avatarButton.iconSize = 20
        home.isHidden = true
        downloadButton.isHidden = true
        mediaButton.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func setExtensionButtons(_ buttons: [ToolbarButton]) {
        extensionActionButtons.forEach { $0.removeFromSuperview() }
        extensionActionButtons = buttons
        for b in buttons {
            b.paletteProvider = { [weak self] in self?.controller?.palette ?? .light }
            addSubview(b)
        }
        needsLayout = true
    }

    override func draw(_ dirtyRect: NSRect) {
        (controller?.palette ?? .light).toolbar.setFill()
        bounds.fill()
    }

    override func layout() {
        super.layout()
        let s = Metrics.toolbarButtonSize
        let y = (bounds.height - s) / 2
        let gap = Metrics.toolbarSpacing
        var x = Metrics.toolbarMargin
        if isPopupMode {
            for b in [back, forward, reload, home, extensionsButton, downloadButton, mediaButton, avatarButton, menuButton] { b.isHidden = true }
            divider.isHidden = true
            extensionActionButtons.forEach { $0.isHidden = true }
            omnibox.frame = NSRect(x: 8, y: (bounds.height - Metrics.locationBarHeight) / 2, width: bounds.width - 16, height: Metrics.locationBarHeight)
            return
        }
        back.isHidden = false; forward.isHidden = false; reload.isHidden = false
        extensionsButton.isHidden = false
        avatarButton.isHidden = false; menuButton.isHidden = false
        home.isHidden = !Settings.shared.showHomeButton
        for b in [back, forward, reload] + (home.isHidden ? [] : [home]) {
            b.frame = NSRect(x: x, y: y, width: s, height: s)
            x += s + gap
        }
        let omniLeft = x - gap + Metrics.locationBarMargin

        var right = bounds.width - Metrics.toolbarMargin
        func place(_ b: NSView) {
            right -= s
            b.frame = NSRect(x: right, y: y, width: s, height: s)
            right -= gap
        }
        place(menuButton)
        place(avatarButton)
        var trailingGroup = false
        if !mediaButton.isHidden { place(mediaButton); trailingGroup = true }
        if !downloadButton.isHidden { place(downloadButton); trailingGroup = true }
        if trailingGroup && (!extensionsButton.isHidden || !extensionActionButtons.isEmpty) {
            divider.isHidden = false
            right += gap
            right -= 9 + 2
            divider.frame = NSRect(x: right, y: (bounds.height - 16) / 2, width: 2, height: 16)
            right -= 9
        } else {
            divider.isHidden = true
        }
        if !extensionsButton.isHidden { place(extensionsButton) }
        for b in extensionActionButtons.reversed() { b.isHidden = false; place(b) }
        right += gap
        let omniRight = right - Metrics.locationBarMargin
        omnibox.frame = NSRect(x: omniLeft, y: (bounds.height - Metrics.locationBarHeight) / 2,
                               width: max(80, omniRight - omniLeft), height: Metrics.locationBarHeight)
    }

    func update(for tab: Tab?) {
        back.isEnabled = tab?.webView.canGoBack ?? false
        forward.isEnabled = tab?.webView.canGoForward ?? false
        let loading = (tab?.isLoading ?? false) && !(tab?.webView.url?.isInternal ?? false)
        reload.iconName = loading ? Icon.stop : Icon.reload
        reload.toolTipText = loading ? "Stop loading this page" : "Reload this page"
        omnibox.refresh()
        needsDisplay = true
    }

    func refreshAll() {
        needsLayout = true
        needsDisplay = true
        for v in subviews { v.needsDisplay = true }
    }
}
