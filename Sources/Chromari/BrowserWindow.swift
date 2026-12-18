import AppKit

/// Borderless-looking window whose traffic lights are vertically centered in the tab strip.
@MainActor
final class BrowserWindow: NSWindow {
    weak var browser: BrowserWindowController?
    var trafficLightHeight: CGFloat = Metrics.tabStripHeight { didSet { layoutTrafficLights() } }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// AppKit can insert a custom content view above the title-bar container, which hides the
    /// traffic lights. Keep the title bar (and its buttons) on top of our content.
    func ensureTitlebarAbove() {
        guard let content = contentView, let theme = content.superview,
              let container = standardWindowButton(.closeButton)?.superview?.superview, container.superview === theme,
              let ci = theme.subviews.firstIndex(of: content), let ti = theme.subviews.firstIndex(of: container), ci > ti else { return }
        theme.addSubview(content, positioned: .below, relativeTo: container)
    }

    /// Positions the close/minimize/zoom buttons the way Chrome does (centered in the tab strip).
    func layoutTrafficLights() {
        guard !styleMask.contains(.fullScreen),
              let close = standardWindowButton(.closeButton),
              let mini = standardWindowButton(.miniaturizeButton),
              let zoom = standardWindowButton(.zoomButton),
              let container = close.superview?.superview else { return }
        ensureTitlebarAbove()
        let h = trafficLightHeight
        var f = container.frame
        if f.height != h || f.minY != frame.height - h {
            f.size.height = h
            f.origin.y = frame.height - h
            container.frame = f
        }
        let spacing = mini.frame.minX - close.frame.minX
        let leftCenter: CGFloat = 20
        let x0 = leftCenter - close.frame.width / 2
        for (i, b) in [close, mini, zoom].enumerated() {
            let y = ((h - b.frame.height) / 2).rounded(.down)
            b.setFrameOrigin(NSPoint(x: x0 + CGFloat(i) * spacing, y: y))
        }
    }

    /// Right edge of the traffic lights in window coordinates (for laying out the tab strip).
    var trafficLightsMaxX: CGFloat {
        guard let zoom = standardWindowButton(.zoomButton) else { return 70 }
        return zoom.frame.maxX
    }

    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        layoutTrafficLights()
    }

    override func sendEvent(_ event: NSEvent) {
        // Mouse side buttons: back / forward.
        if event.type == .otherMouseDown, let b = browser {
            if event.buttonNumber == 3 { b.goBack(nil); return }
            if event.buttonNumber == 4 { b.goForward(nil); return }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let b = browser, b.handleShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if let b = browser, b.handleShortcut(event) { return }
        super.keyDown(with: event)
    }
}

/// Root view: draws the frame color and stacks tab strip / toolbar / bookmarks bar / content.
@MainActor
final class BrowserRootView: NSView {
    weak var controller: BrowserWindowController?
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        controller?.layoutChrome()
        (window as? BrowserWindow)?.layoutTrafficLights()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = controller else { return }
        c.palette.frameColor(active: window?.isMainWindow ?? true).setFill()
        bounds.fill()
        // Separator between browser chrome and the page.
        c.palette.contentSeparator.setFill()
        NSRect(x: 0, y: c.contentTop - 1, width: bounds.width, height: 1).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        controller?.appearanceChanged()
    }
}

/// Popup windows (window.open with features) show a compact title bar instead of tabs.
@MainActor
final class PopupTitleView: NSView {
    weak var controller: BrowserWindowController?
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let c = controller else { return }
        c.palette.frameColor(active: window?.isMainWindow ?? true).setFill()
        bounds.fill()
        let title = c.activeTab?.title ?? ""
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: c.palette.tabTitle]
        let s = NSAttributedString(string: title, attributes: attrs)
        let size = s.size()
        let maxW = bounds.width - 180
        s.draw(with: NSRect(x: max(80, (bounds.width - min(size.width, maxW)) / 2), y: (bounds.height - size.height) / 2, width: maxW, height: size.height),
               options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { TabStripView.performTitlebarDoubleClick(window) } else { window?.performDrag(with: event) }
    }
}
