import AppKit

/// The location bar: page-info chip, URL/search field, star, zoom, AI Mode chip, suggestions popup.
@MainActor
final class OmniboxView: NSView, NSTextFieldDelegate {
    weak var controller: BrowserWindowController?
    let field = OmniboxTextField()
    /// Created only while suggestions are visible (a hidden panel confuses accessibility clients).
    private var popupWindow: OmniboxPopup?
    private var popup: OmniboxPopup {
        if let p = popupWindow { return p }
        let p = OmniboxPopup()
        p.onPick = { [weak self] idx, event in self?.activate(index: idx, event: event) }
        p.onHover = { [weak self] idx in self?.selectedIndex = idx; self?.popupWindow?.selected = idx }
        popupWindow = p
        return p
    }
    private var popupVisible: Bool { popupWindow?.isVisible ?? false }
    private let autocomplete = AutocompleteController()
    private var suggestions: [Suggestion] = []
    private var selectedIndex = 0
    private var userText = ""
    private var preventInline = false
    private var hovering = false
    private var hoverPart: Part = .none
    private var pressedPart: Part = .none
    private var trackingArea: NSTrackingArea?
    private(set) var isEditing = false
    private var aiMode = false
    var readOnly = false

    private enum Part { case none, chip, star, zoom, aiMode }

    override var isFlipped: Bool { true }
    private var palette: Palette { controller?.palette ?? .light }

    override init(frame: NSRect) {
        super.init(frame: frame)
        field.omnibox = self
        field.delegate = self
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: Metrics.omniboxFontSize)
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.cell?.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        addSubview(field)
        autocomplete.onResult = { [weak self] s, inline in self?.showResults(s, inline: inline) }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: State from the tab

    private var tab: Tab? { controller?.activeTab }

    func refresh() {
        guard !isEditing else { needsDisplay = true; layoutSubviews(); return }
        if let t = tab, let edit = t.omniboxEditText {
            field.attributedStringValue = NSAttributedString(string: edit, attributes: plainAttrs)
        } else {
            field.attributedStringValue = displayString()
        }
        updatePlaceholder()
        autocomplete.isPrivate = controller?.isPrivate ?? false
        layoutSubviews()
        needsDisplay = true
    }

    private var plainAttrs: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: Metrics.omniboxFontSize), .foregroundColor: palette.omniboxText]
    }

    private func updatePlaceholder() {
        let engine = Settings.shared.searchEngine.name
        field.placeholderAttributedString = NSAttributedString(string: "Search \(engine) or type a URL", attributes: [
            .font: NSFont.systemFont(ofSize: Metrics.omniboxFontSize), .foregroundColor: palette.omniboxDim])
    }

    /// Chrome-style formatting: host emphasized, rest dimmed; empty on the New Tab page.
    private func displayString() -> NSAttributedString {
        guard let t = tab, let url = t.url, !t.isNewTabPage else { return NSAttributedString(string: "") }
        let full = Settings.shared.showFullURLs
        let text: String
        if url.isInternal, url.host == "view-source", let src = t.webView.title, src.hasPrefix("view-source:") {
            text = src
        } else {
            text = url.chromeDisplayString(full: full)
        }
        let s = NSMutableAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: Metrics.omniboxFontSize), .foregroundColor: palette.omniboxDim])
        if let host = url.host, url.isWebURL {
            let h = full ? host : (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
            let r = (text as NSString).range(of: h)
            if r.location != NSNotFound { s.addAttribute(.foregroundColor, value: palette.omniboxText, range: NSRange(location: 0, length: r.location + r.length)) }
            if full, let schemeRange = Optional((text as NSString).range(of: "\(url.scheme ?? "")://")), schemeRange.location == 0 {
                s.addAttribute(.foregroundColor, value: palette.omniboxDim, range: schemeRange)
            }
        } else {
            s.addAttribute(.foregroundColor, value: palette.omniboxText, range: NSRange(location: 0, length: s.length))
        }
        return s
    }

    // MARK: Layout

    /// Page-info chip: a 24pt white circle (or pill with a label) 5pt from the leading edge.
    private var chipRect: CGRect {
        let h: CGFloat = 24
        let y = ((bounds.height - h) / 2).rounded(.down)
        if isEditing || tab == nil || tab!.isNewTabPage {
            return CGRect(x: 5, y: y, width: 24, height: h)
        }
        let label = chipLabel
        let w = label.isEmpty ? 24 : 24 + labelWidth(label) + 8
        return CGRect(x: 5, y: y, width: w, height: h)
    }

    private var showsChipBackground: Bool { !isEditing && !(tab?.isNewTabPage ?? true) && !readOnly || (readOnly && tab != nil) }

    private var chipLabel: String {
        guard !isEditing, let t = tab, !t.isNewTabPage else { return "" }
        switch t.security {
        case .insecure: return "Not secure"
        case .certError: return "Not secure"
        case .internalPage: return "Chromari"
        case .file: return "File"
        case .extensionPage:
            if let u = t.url, let ctx = ExtensionManager.shared.controller?.extensionContext(for: u) {
                return String((ctx.webExtension.displayShortName ?? ctx.webExtension.displayName ?? "Extension").prefix(24))
            }
            return "Extension"
        default: return ""
        }
    }

    private func labelWidth(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width)
    }

    private var showsStar: Bool {
        guard !readOnly, let t = tab, !isEditing, !t.isNewTabPage, let u = t.url else { return false }
        return !u.isInternal || u.host == "history" || u.host == "downloads" || u.host == "settings" || u.host == "bookmarks" || u.host == "extensions"
    }

    private var showsZoom: Bool {
        guard let t = tab, !isEditing else { return false }
        return abs(t.zoom - 1) > 0.001
    }

    private var showsAIMode: Bool { !readOnly && isEditing && Settings.shared.searchEngine.supportsAIMode }

    private var starRect: CGRect { CGRect(x: bounds.width - 5 - 28, y: (bounds.height - 28) / 2, width: 28, height: 28) }

    private var zoomRect: CGRect {
        let right = showsStar ? starRect.minX - 2 : bounds.width - 5
        return CGRect(x: right - 28, y: (bounds.height - 28) / 2, width: 28, height: 28)
    }

    private var aiModeRect: CGRect {
        let w = 26 + labelWidth("AI Mode") + 12
        return CGRect(x: bounds.width - 4 - w, y: (bounds.height - 26) / 2, width: w, height: 26)
    }

    private func layoutSubviews() {
        var right = bounds.width - 10
        if showsAIMode { right = aiModeRect.minX - 6 }
        else if showsStar { right = (showsZoom ? zoomRect.minX : starRect.minX) - 2 }
        else if showsZoom { right = zoomRect.minX - 2 }
        let left = chipRect.maxX + 9
        let h: CGFloat = 20
        field.frame = CGRect(x: left, y: (bounds.height - h) / 2, width: max(10, right - left), height: h)
        positionPopup()
    }

    override func layout() {
        super.layout()
        layoutSubviews()
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let p = palette
        let pill = NSBezierPath(roundedRect: bounds, radius: bounds.height / 2)
        let popupOpen = popupVisible
        if isEditing {
            if popupOpen {
                // Expanded look: white card joined with the popup below.
                NSGraphicsContext.saveGraphicsState()
                let sh = NSShadow()
                sh.shadowColor = NSColor.black.withAlphaComponent(p.isDark ? 0.5 : 0.18)
                sh.shadowBlurRadius = 8
                sh.shadowOffset = NSSize(width: 0, height: -1)
                sh.set()
                p.popupBg.setFill()
                let top = NSBezierPath()
                let r = bounds.height / 2
                top.move(to: NSPoint(x: 0, y: bounds.maxY))
                top.line(to: NSPoint(x: 0, y: r))
                top.appendArc(withCenter: NSPoint(x: r, y: r), radius: r, startAngle: 180, endAngle: 270, clockwise: false)
                top.line(to: NSPoint(x: bounds.maxX - r, y: 0))
                top.appendArc(withCenter: NSPoint(x: bounds.maxX - r, y: r), radius: r, startAngle: 270, endAngle: 0, clockwise: false)
                top.line(to: NSPoint(x: bounds.maxX, y: bounds.maxY))
                top.close()
                top.fill()
                NSGraphicsContext.restoreGraphicsState()
            } else {
                p.omniboxFocusedBg.setFill()
                pill.fill()
                p.focusRing.setStroke()
                let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), radius: bounds.height / 2 - 1)
                ring.lineWidth = 2
                ring.stroke()
            }
        } else {
            (hovering && !readOnly ? p.omniboxBgHover : p.omniboxBg).setFill()
            pill.fill()
        }

        // Leading chip.
        let chip = chipRect
        if showsChipBackground {
            p.chipBg.setFill()
            NSBezierPath(roundedRect: chip, radius: chip.height / 2).fill()
        }
        if !isEditing && (hoverPart == .chip || pressedPart == .chip) && !(tab?.isNewTabPage ?? true) {
            (pressedPart == .chip ? p.pressedFill : p.hoverFill).setFill()
            NSBezierPath(roundedRect: chip, radius: chip.height / 2).fill()
        }
        let iconRect = CGRect(x: chip.minX + 4, y: chip.midY - 8, width: 16, height: 16)
        if isEditing || tab?.isNewTabPage ?? true {
            let engineIcon = FaviconStore.shared.image(for: URL(string: Settings.shared.searchEngine.home))
            if aiMode {
                Icon.draw(Icon.searchSpark, in: iconRect, color: p.accent)
            } else if let engineIcon, !isEditing || field.stringValue.isEmpty || URLFixer.fix(field.stringValue) == nil {
                engineIcon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else if URLFixer.fix(field.stringValue) != nil {
                Icon.defaultFavicon(color: p.icon).draw(in: iconRect)
            } else {
                Icon.draw(Icon.search, in: iconRect, color: p.icon)
            }
        } else if let t = tab {
            switch t.security {
            case .insecure, .certError:
                Icon.draw(t.security == .certError ? Icon.dangerous : Icon.notSecure, in: iconRect, color: t.security == .certError ? p.notSecure : p.icon)
            case .internalPage:
                Icon.internalPageIcon(color: p.icon).draw(in: iconRect)
            case .file:
                Icon.draw(Icon.info, in: iconRect, color: p.icon)
            case .extensionPage:
                if let u = t.url, let img = ExtensionManager.shared.controller?.extensionContext(for: u)?.webExtension.icon(for: CGSize(width: 16, height: 16)) {
                    img.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                } else {
                    Icon.draw(Icon.extensions, in: iconRect, color: p.icon)
                }
            default:
                Icon.draw(Icon.pageInfo, in: iconRect, color: p.icon)
            }
            let label = chipLabel
            if !label.isEmpty {
                let color = t.security == .certError ? p.notSecure : p.omniboxText
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: color]
                let sz = (label as NSString).size(withAttributes: attrs)
                (label as NSString).draw(at: NSPoint(x: iconRect.maxX + 4, y: chip.midY - sz.height / 2), withAttributes: attrs)
            }
        }

        if showsZoom, let t = tab {
            let r = zoomRect
            if hoverPart == .zoom { p.hoverFill.setFill(); NSBezierPath(ovalIn: r).fill() }
            Icon.draw(t.zoom > 1 ? Icon.zoomIn : Icon.zoomOut, in: CGRect(x: r.midX - 9, y: r.midY - 9, width: 18, height: 18), color: p.icon)
        }
        if showsStar, let t = tab {
            let r = starRect
            if hoverPart == .star || pressedPart == .star { (pressedPart == .star ? p.pressedFill : p.hoverFill).setFill(); NSBezierPath(ovalIn: r).fill() }
            let starred = BookmarkStore.shared.bookmark(for: t.url) != nil
            Icon.draw(starred ? Icon.starFilled : Icon.star, in: CGRect(x: r.midX - 9, y: r.midY - 9, width: 18, height: 18), color: starred ? p.accent : p.icon)
        }
        if showsAIMode {
            let r = aiModeRect
            let bg = aiMode ? p.accent.withAlphaComponent(0.14) : (p.isDark ? NSColor(white: 1, alpha: 0.08) : NSColor(hex: 0xF0F4F9))
            bg.setFill()
            NSBezierPath(roundedRect: r, radius: r.height / 2).fill()
            if hoverPart == .aiMode { p.hoverFill.setFill(); NSBezierPath(roundedRect: r, radius: r.height / 2).fill() }
            Icon.draw(Icon.searchSpark, in: CGRect(x: r.minX + 8, y: r.midY - 8, width: 16, height: 16), color: aiMode ? p.accent : p.omniboxText)
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: aiMode ? p.accent : p.omniboxText]
            let sz = ("AI Mode" as NSString).size(withAttributes: attrs)
            ("AI Mode" as NSString).draw(at: NSPoint(x: r.minX + 28, y: r.midY - sz.height / 2), withAttributes: attrs)
        }
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        trackingArea = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self, userInfo: nil)
        addTrackingArea(trackingArea!)
    }

    private func part(at p: NSPoint) -> Part {
        if showsAIMode && aiModeRect.contains(p) { return .aiMode }
        if showsStar && starRect.contains(p) { return .star }
        if showsZoom && zoomRect.contains(p) { return .zoom }
        if chipRect.contains(p) { return .chip }
        return .none
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; hoverPart = .none; needsDisplay = true }
    override func mouseMoved(with event: NSEvent) {
        let p = part(at: convert(event.locationInWindow, from: nil))
        if p != hoverPart { hoverPart = p; needsDisplay = true }
    }

    override func cursorUpdate(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if part(at: p) == .none && !readOnly { NSCursor.iBeam.set() } else { NSCursor.arrow.set() }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let pt = part(at: p)
        if pt == .none {
            if !readOnly { focus(selectAll: true) }
            return
        }
        pressedPart = pt
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let pt = pressedPart
        pressedPart = .none
        needsDisplay = true
        guard pt != .none, part(at: p) == pt else { return }
        switch pt {
        case .star: controller?.bookmarkCurrentPage(anchor: self, rect: starRect)
        case .zoom: controller?.showZoomPopover(anchor: self, rect: zoomRect)
        case .chip: controller?.showPageInfo(anchor: self, rect: chipRect)
        case .aiMode:
            aiMode.toggle()
            if field.currentEditor() == nil { focus(selectAll: false) }
            needsDisplay = true
        case .none: break
        }
    }

    // MARK: Editing

    func focus(selectAll: Bool) {
        guard let w = window, !readOnly else { return }
        if field.currentEditor() == nil {
            w.makeFirstResponder(field)
        }
        if selectAll { field.currentEditor()?.selectAll(nil) }
    }

    func beganEditing() {
        guard !isEditing else { return }
        isEditing = true
        if let t = tab, t.omniboxEditText == nil, let u = t.url, !t.isNewTabPage {
            field.stringValue = u.isInternal ? u.absoluteString : (u.absoluteString.removingPercentEncoding ?? u.absoluteString)
        }
        field.textColor = palette.omniboxText
        userText = field.stringValue
        layoutSubviews()
        needsDisplay = true
        DispatchQueue.main.async { [weak self] in self?.field.currentEditor()?.selectAll(nil) }
    }

    func controlTextDidBeginEditing(_ obj: Notification) { beganEditing() }

    func controlTextDidChange(_ obj: Notification) {
        guard let editor = field.currentEditor() else { return }
        let text = field.stringValue
        let sel = editor.selectedRange
        let caretAtEnd = sel.location + sel.length == (text as NSString).length
        let allow = !preventInline && caretAtEnd && text.count > userText.count
        preventInline = false
        userText = text
        tab?.omniboxEditText = text
        autocomplete.start(text, allowInline: allow)
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        endEditing(revert: false)
    }

    func endEditing(revert: Bool) {
        isEditing = false
        aiMode = false
        closePopup()
        if revert || (tab?.omniboxEditText ?? "") == (tab?.url?.absoluteString ?? "") { tab?.omniboxEditText = nil }
        refresh()
    }

    func revert() {
        tab?.omniboxEditText = nil
        closePopup()
        if let t = tab, let u = t.url, !t.isNewTabPage {
            field.stringValue = u.isInternal ? u.absoluteString : (u.absoluteString.removingPercentEncoding ?? u.absoluteString)
        } else {
            field.stringValue = ""
        }
        userText = field.stringValue
        field.currentEditor()?.selectAll(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            commit(event: NSApp.currentEvent)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if popupVisible {
                // Restore the user's typed text and close the popup.
                field.stringValue = userText
                closePopup()
            } else if (tab?.omniboxEditText ?? nil) != nil || field.stringValue != (tab?.url?.absoluteString ?? "") {
                revert()
            } else {
                controller?.focusWebContent()
            }
            return true
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(1); return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(-1); return true
        case #selector(NSResponder.insertTab(_:)):
            if popupVisible { moveSelection(1); return true }
            return false
        case #selector(NSResponder.insertBacktab(_:)):
            if popupVisible { moveSelection(-1); return true }
            return false
        case #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteForward(_:)),
             #selector(NSResponder.deleteWordBackward(_:)), #selector(NSResponder.deleteWordForward(_:)),
             #selector(NSResponder.deleteToBeginningOfLine(_:)), #selector(NSResponder.deleteToEndOfLine(_:)):
            preventInline = true
            // Deleting the selected inline completion should leave just the typed text.
            let r = textView.selectedRange()
            if sel == #selector(NSResponder.deleteBackward(_:)), r.length > 0, r.location + r.length == (field.stringValue as NSString).length {
                textView.insertText("", replacementRange: r)
                return true
            }
            return false
        case #selector(NSResponder.moveRight(_:)), #selector(NSResponder.moveToEndOfLine(_:)), #selector(NSResponder.moveToEndOfDocument(_:)):
            return false
        default:
            return false
        }
    }

    private func moveSelection(_ delta: Int) {
        guard popupVisible, !suggestions.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + suggestions.count) % suggestions.count
        popup.selected = selectedIndex
        let s = suggestions[selectedIndex]
        field.stringValue = s.kind == .whatYouTyped ? userText : s.fillText
        field.currentEditor()?.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
    }

    private func showResults(_ list: [Suggestion], inline: String?) {
        guard isEditing else { return }
        suggestions = list
        selectedIndex = 0
        if let inline, !inline.isEmpty, let editor = field.currentEditor() {
            let typed = userText
            let sel = editor.selectedRange
            if sel.location + sel.length == (field.stringValue as NSString).length, field.stringValue.lowercased().hasPrefix(typed.lowercased()) {
                field.stringValue = typed + inline
                editor.selectedRange = NSRange(location: (typed as NSString).length, length: (inline as NSString).length)
            }
        }
        if list.isEmpty { closePopup() } else { openPopup() }
    }

    private func openPopup() {
        guard let w = window else { return }
        popup.palette = palette
        popup.items = suggestions
        popup.selected = selectedIndex
        popup.highlightText = userText
        if popup.parent == nil { w.addChildWindow(popup, ordered: .above) }
        positionPopup()
        popup.orderFront(nil)
        needsDisplay = true
    }

    private func positionPopup() {
        guard let popup = popupWindow, let w = window else { return }
        let inWindow = convert(bounds, to: nil)
        let screen = w.convertToScreen(inWindow)
        let h = popup.contentHeight
        let shadowPad = OmniboxPopup.shadowPad
        popup.setFrame(NSRect(x: screen.minX - shadowPad, y: screen.minY - h - shadowPad, width: screen.width + shadowPad * 2, height: h + shadowPad), display: true)
    }

    func closePopup() {
        autocomplete.stop()
        if let p = popupWindow {
            p.parent?.removeChildWindow(p)
            p.orderOut(nil)
            popupWindow = nil
        }
        suggestions = []
        needsDisplay = true
    }

    private func commit(event: NSEvent?) {
        let text = field.stringValue.trimmed
        guard !text.isEmpty else { return }
        var target: URL
        var typedFallback = false
        if aiMode, Settings.shared.searchEngine.supportsAIMode {
            target = Settings.shared.searchEngine.aiModeURL(text)
        } else if popupVisible, selectedIndex < suggestions.count, suggestions[selectedIndex].kind != .whatYouTyped {
            target = suggestions[selectedIndex].url
        } else {
            target = URLFixer.destination(for: text)
        }
        if !text.contains("://"), let fixed = URLFixer.fix(text), fixed.scheme == "https", target == fixed { typedFallback = true }
        let flags = event?.modifierFlags ?? []
        tab?.omniboxEditText = nil
        closePopup()
        controller?.navigate(to: target, typed: true, httpFallback: typedFallback, modifiers: flags)
    }

    private func activate(index: Int, event: NSEvent?) {
        guard index < suggestions.count else { return }
        let s = suggestions[index]
        tab?.omniboxEditText = nil
        let flags = event?.modifierFlags ?? []
        closePopup()
        controller?.navigate(to: s.url, typed: true, httpFallback: false, modifiers: flags)
    }

    /// Paste and go / search from the context menu.
    func pasteAndGo() {
        guard let s = NSPasteboard.general.string(forType: .string)?.trimmed, !s.isEmpty else { return }
        controller?.navigate(to: URLFixer.destination(for: s), typed: true, httpFallback: URLFixer.fix(s) != nil && !s.contains("://"), modifiers: [])
    }
}

/// Text field that selects everything on the first click (Chrome behavior).
@MainActor
final class OmniboxTextField: NSTextField {
    weak var omnibox: OmniboxView?

    override func mouseDown(with event: NSEvent) {
        if currentEditor() == nil {
            window?.makeFirstResponder(self)
            currentEditor()?.selectAll(nil)
            return
        }
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { omnibox?.beganEditing() }
        return ok
    }

    func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        if let s = NSPasteboard.general.string(forType: .string), !s.trimmed.isEmpty {
            let title = URLFixer.fix(s) != nil ? "Paste and Go" : "Paste and Search"
            let item = NSMenuItem(title: title, action: #selector(pasteAndGoAction), keyEquivalent: "")
            item.target = self
            if let pasteIndex = menu.items.firstIndex(where: { $0.action == #selector(NSText.paste(_:)) }) {
                menu.insertItem(item, at: pasteIndex + 1)
            } else {
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func pasteAndGoAction() { omnibox?.pasteAndGo() }
}

/// Suggestions dropdown (child window so it can extend over the page).
@MainActor
final class OmniboxPopup: NSPanel {
    static let shadowPad: CGFloat = 12
    var onPick: ((Int, NSEvent?) -> Void)?
    var onHover: ((Int) -> Void)?
    var palette: Palette = .light { didSet { view.needsDisplay = true } }
    var items: [Suggestion] = [] { didSet { view.needsDisplay = true } }
    var selected = 0 { didSet { view.needsDisplay = true } }
    var highlightText = ""
    private let view = PopupView()
    static let rowHeight: CGFloat = 36

    var contentHeight: CGFloat { CGFloat(items.count) * Self.rowHeight + 10 }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        view.popup = self
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    final class PopupView: NSView {
        weak var popup: OmniboxPopup?
        private var tracking: NSTrackingArea?
        override var isFlipped: Bool { true }

        var card: CGRect { bounds.insetBy(dx: OmniboxPopup.shadowPad, dy: 0).divided(atDistance: bounds.height - OmniboxPopup.shadowPad, from: .minYEdge).slice }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let t = tracking { removeTrackingArea(t) }
            tracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(tracking!)
        }

        private func row(at p: NSPoint) -> Int? {
            guard let popup, card.contains(p) else { return nil }
            let i = Int((p.y - 5) / OmniboxPopup.rowHeight)
            return i >= 0 && i < popup.items.count ? i : nil
        }

        override func mouseMoved(with event: NSEvent) {
            if let i = row(at: convert(event.locationInWindow, from: nil)), let popup, i != popup.selected { popup.onHover?(i) }
        }

        override func mouseUp(with event: NSEvent) {
            if let i = row(at: convert(event.locationInWindow, from: nil)) { popup?.onPick?(i, event) }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let popup else { return }
            let p = popup.palette
            let c = card
            let radius: CGFloat = 17
            let path = NSBezierPath()
            path.move(to: NSPoint(x: c.minX, y: c.minY))
            path.line(to: NSPoint(x: c.maxX, y: c.minY))
            path.line(to: NSPoint(x: c.maxX, y: c.maxY - radius))
            path.appendArc(withCenter: NSPoint(x: c.maxX - radius, y: c.maxY - radius), radius: radius, startAngle: 0, endAngle: 90, clockwise: false)
            path.line(to: NSPoint(x: c.minX + radius, y: c.maxY))
            path.appendArc(withCenter: NSPoint(x: c.minX + radius, y: c.maxY - radius), radius: radius, startAngle: 90, endAngle: 180, clockwise: false)
            path.close()
            NSGraphicsContext.saveGraphicsState()
            // Shadow only below/at the sides, clipped away from the top seam.
            NSBezierPath(rect: NSRect(x: 0, y: c.minY + 1, width: bounds.width, height: bounds.height)).addClip()
            let sh = NSShadow()
            sh.shadowColor = NSColor.black.withAlphaComponent(p.isDark ? 0.5 : 0.18)
            sh.shadowBlurRadius = 8
            sh.shadowOffset = NSSize(width: 0, height: -2)
            sh.set()
            p.popupBg.setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
            p.popupBg.setFill()
            path.fill()
            // Hairline separating input from results.
            p.contentSeparator.setFill()
            NSRect(x: c.minX + 16, y: c.minY, width: c.width - 32, height: 1).fill()

            for (i, s) in popup.items.enumerated() {
                let r = NSRect(x: c.minX, y: 5 + CGFloat(i) * OmniboxPopup.rowHeight, width: c.width, height: OmniboxPopup.rowHeight)
                if i == popup.selected {
                    p.popupSelected.setFill()
                    NSRect(x: c.minX, y: r.minY, width: c.width, height: r.height).fill()
                    p.accent.setFill()
                    NSBezierPath(roundedRect: NSRect(x: c.minX, y: r.minY + 6, width: 4, height: r.height - 12), radius: 2).fill()
                }
                drawRow(s, in: r, palette: p)
            }
        }

        private func drawRow(_ s: Suggestion, in r: NSRect, palette p: Palette) {
            let iconRect = NSRect(x: r.minX + 14, y: r.midY - 10, width: 20, height: 20)
            let icon16 = iconRect.insetBy(dx: 2, dy: 2)
            if s.isSearch {
                Icon.draw(Icon.search, in: icon16, color: p.icon)
            } else if s.kind == .history {
                if let fav = FaviconStore.shared.image(for: s.url) { fav.draw(in: icon16) } else { Icon.draw(Icon.history, in: icon16, color: p.icon) }
            } else if s.kind == .bookmark {
                if let fav = FaviconStore.shared.image(for: s.url) { fav.draw(in: icon16) } else { Icon.draw(Icon.star, in: icon16, color: p.icon) }
            } else if let fav = FaviconStore.shared.image(for: s.url) {
                fav.draw(in: icon16)
            } else {
                Icon.defaultFavicon(color: p.icon).draw(in: icon16)
            }
            let font = NSFont.systemFont(ofSize: 14)
            let bold = NSFont.systemFont(ofSize: 14, weight: .semibold)
            let line = NSMutableAttributedString()
            let typed = popup?.highlightText.lowercased() ?? ""
            if s.isSearch {
                // Chrome bolds the suggested completion, not the typed prefix.
                let t = s.title
                if !typed.isEmpty, t.lowercased().hasPrefix(typed), s.kind != .whatYouTyped {
                    line.append(NSAttributedString(string: String(t.prefix(typed.count)), attributes: [.font: font, .foregroundColor: p.popupText]))
                    line.append(NSAttributedString(string: String(t.dropFirst(typed.count)), attributes: [.font: bold, .foregroundColor: p.popupText]))
                } else {
                    line.append(NSAttributedString(string: t, attributes: [.font: font, .foregroundColor: p.popupText]))
                }
                if !s.detail.isEmpty {
                    line.append(NSAttributedString(string: " - \(s.detail)", attributes: [.font: font, .foregroundColor: p.popupDim]))
                }
            } else {
                line.append(NSAttributedString(string: s.title, attributes: [.font: font, .foregroundColor: p.popupText]))
                if !s.detail.isEmpty && s.detail != s.title {
                    line.append(NSAttributedString(string: " - ", attributes: [.font: font, .foregroundColor: p.popupDim]))
                    line.append(NSAttributedString(string: s.detail, attributes: [.font: font, .foregroundColor: p.popupURL]))
                }
            }
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            line.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: line.length))
            let textRect = NSRect(x: iconRect.maxX + 14, y: r.midY - 9.5, width: r.maxX - iconRect.maxX - 30, height: 19)
            line.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}
