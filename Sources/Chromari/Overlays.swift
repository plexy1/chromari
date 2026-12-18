import WebKit

/// Chrome's find bar (top-right of the page): field, "n/m", ↑ ↓, ✕.
@MainActor
final class FindBarView: NSView, NSTextFieldDelegate {
    weak var controller: BrowserWindowController?
    let field = NSTextField()
    private let countLabel = NSTextField(labelWithString: "")
    private let prev = ToolbarButton(icon: "keyboard_arrow_up_chrome_refresh_old")
    private let next = ToolbarButton(icon: Icon.tabSearch)
    private let close = ToolbarButton(icon: Icon.close)
    private var lastQuery = ""
    private var count = 0

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 13)
        field.delegate = self
        field.cell?.isScrollable = true
        countLabel.font = NSFont.systemFont(ofSize: 12)
        countLabel.alignment = .right
        for b in [prev, next, close] {
            b.frame.size = NSSize(width: 28, height: 28)
            b.iconSize = 18
            b.paletteProvider = { [weak self] in self?.controller?.palette ?? .light }
            addSubview(b)
        }
        close.iconSize = 16
        prev.toolTipText = "Previous"
        next.toolTipText = "Next"
        close.toolTipText = "Close"
        prev.onClick = { [weak self] _ in self?.step(forward: false) }
        next.onClick = { [weak self] _ in self?.step(forward: true) }
        close.onClick = { [weak self] _ in self?.controller?.hideFindBar() }
        addSubview(field)
        addSubview(countLabel)
        shadow = {
            let s = NSShadow()
            s.shadowColor = NSColor.black.withAlphaComponent(0.25)
            s.shadowBlurRadius = 6
            s.shadowOffset = NSSize(width: 0, height: -2)
            return s
        }()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let p = controller?.palette ?? .light
        p.popupBg.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), radius: 8).fill()
        p.contentSeparator.setFill()
        NSRect(x: countLabel.frame.maxX + 8, y: 10, width: 1, height: bounds.height - 20).fill()
    }

    override func layout() {
        super.layout()
        let p = controller?.palette ?? .light
        countLabel.textColor = p.omniboxDim
        field.textColor = p.omniboxText
        let h = bounds.height
        close.frame.origin = NSPoint(x: bounds.width - 8 - 28, y: (h - 28) / 2)
        next.frame.origin = NSPoint(x: close.frame.minX - 2 - 28, y: (h - 28) / 2)
        prev.frame.origin = NSPoint(x: next.frame.minX - 2 - 28, y: (h - 28) / 2)
        countLabel.frame = NSRect(x: prev.frame.minX - 17 - 60, y: (h - 16) / 2, width: 60, height: 16)
        field.frame = NSRect(x: 14, y: (h - 18) / 2, width: countLabel.frame.minX - 14 - 6, height: 18)
    }

    func activate(prefill: String?) {
        if let prefill, !prefill.isEmpty { field.stringValue = prefill }
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        if !field.stringValue.isEmpty { search(field.stringValue) }
    }

    func controlTextDidChange(_ obj: Notification) { search(field.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            step(forward: !(NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false)); return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) { controller?.hideFindBar(); return true }
        return false
    }

    private var webView: WKWebView? { controller?.activeTab?.webView }

    func search(_ q: String) {
        lastQuery = q
        guard let wv = webView else { return }
        let js = "window.__chromariFind ? window.__chromariFind.search(\(jsonString(q))) : {count:0,index:0}"
        wv.evaluateJavaScript(js, in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.lastQuery == q else { return }
            if case .success(let v) = result, let d = v as? [String: Any] { self.show(d) } else { self.show(["count": 0, "index": 0]) }
        }
    }

    func step(forward: Bool) {
        guard let wv = webView else { return }
        if field.stringValue != lastQuery { search(field.stringValue); return }
        let js = "window.__chromariFind ? window.__chromariFind.\(forward ? "next" : "prev")() : {count:0,index:0}"
        wv.evaluateJavaScript(js, in: nil, in: .defaultClient) { [weak self] result in
            if case .success(let v) = result, let d = v as? [String: Any] { self?.show(d) }
        }
    }

    private func show(_ d: [String: Any]) {
        let c = (d["count"] as? NSNumber)?.intValue ?? 0
        let i = (d["index"] as? NSNumber)?.intValue ?? 0
        count = c
        countLabel.stringValue = lastQuery.isEmpty ? "" : "\(i)/\(c)"
        let p = controller?.palette ?? .light
        countLabel.textColor = (c == 0 && !lastQuery.isEmpty) ? p.notSecure : p.omniboxDim
        prev.isEnabled = c > 0
        next.isEnabled = c > 0
        needsDisplay = true
    }

    func finish(on tab: Tab?) {
        tab?.webView.evaluateJavaScript("window.__chromariFind && window.__chromariFind.finish()", in: nil, in: .defaultClient, completionHandler: nil)
    }

    func clear(on tab: Tab?) {
        tab?.webView.evaluateJavaScript("window.__chromariFind && window.__chromariFind.clear()", in: nil, in: .defaultClient, completionHandler: nil)
    }
}

/// Bottom-left status bubble showing hovered link URLs.
@MainActor
final class StatusBubbleView: NSView {
    weak var controller: BrowserWindowController?
    private let label = NSTextField(labelWithString: "")
    private var hideTimer: Timer?
    var text: String = "" {
        didSet {
            hideTimer?.invalidate()
            if text.isEmpty {
                hideTimer = scheduleTimer(0.25) { [weak self] in self?.isHidden = true }
            } else {
                label.stringValue = text
                isHidden = false
                superview?.needsLayout = true
            }
        }
    }
    var onRight = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = NSFont.systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    var idealWidth: CGFloat { ceil(label.attributedStringValue.size().width) + 16 }

    override func layout() {
        super.layout()
        label.frame = bounds.insetBy(dx: 8, dy: 0).offsetBy(dx: 0, dy: (bounds.height - 16) / 2 - 0).divided(atDistance: 16, from: .minYEdge).slice
        label.frame.origin.y = (bounds.height - 16) / 2
        label.frame.size.height = 16
        label.textColor = controller?.palette.bubbleText ?? .black
    }

    override func draw(_ dirtyRect: NSRect) {
        let p = controller?.palette ?? .light
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), radius: 4)
        p.bubbleBg.setFill()
        path.fill()
        p.bubbleBorder.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// Container for the active web view plus overlays.
@MainActor
final class ContentContainerView: NSView {
    weak var controller: BrowserWindowController?
    override var isFlipped: Bool { true }

    // Pages are white (or dark) while loading or when WebKit hasn't painted yet.
    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        ((controller?.palette.isDark ?? false) ? NSColor(hex: 0x202124) : NSColor.white).setFill()
        bounds.intersection(dirtyRect).fill()
    }

    override func layout() {
        super.layout()
        controller?.layoutContent()
    }
}
