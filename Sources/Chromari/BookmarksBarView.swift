import AppKit

private let bookmarkDragType = NSPasteboard.PasteboardType("app.chromari.bookmark-id")

/// One button on the bookmarks bar (favicon + label, pill highlight).
@MainActor
final class BookmarkButton: NSView, NSDraggingSource {
    enum Kind { case bookmark(BookmarkNode), folder(BookmarkNode), apps, overflow, allBookmarks }
    let kind: Kind
    weak var bar: BookmarksBarView?
    private var hovering = false
    private var pressed = false
    private var tracking: NSTrackingArea?
    private var mouseDownPoint: NSPoint?
    static let font = NSFont.systemFont(ofSize: Metrics.uiFontSize)
    static let maxWidth: CGFloat = 150

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        switch kind {
        case .bookmark(let n): toolTip = n.title.isEmpty ? n.url : "\(n.title)\n\(n.url ?? "")"
        case .folder(let n): toolTip = n.title
        case .apps: toolTip = "Shortcuts"
        case .overflow: toolTip = "Show more bookmarks"
        case .allBookmarks: toolTip = "All Bookmarks"
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    var title: String {
        switch kind {
        case .bookmark(let n): return n.title
        case .folder(let n): return n.title
        case .allBookmarks: return "All Bookmarks"
        default: return ""
        }
    }

    var preferredWidth: CGFloat {
        switch kind {
        case .apps, .overflow: return 28
        default:
            let t = title
            if t.isEmpty { return 28 }
            let w = ceil((t as NSString).size(withAttributes: [.font: Self.font]).width)
            return min(Self.maxWidth, 7 + 16 + 6 + w + 8)
        }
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
        guard let bar else { return }
        let p = bar.palette
        let pill = NSBezierPath(roundedRect: bounds, radius: bounds.height / 2)
        if pressed { p.pressedFill.setFill(); pill.fill() } else if hovering { p.hoverFill.setFill(); pill.fill() }
        if !(window?.isMainWindow ?? true) { NSGraphicsContext.current?.cgContext.setAlpha(Palette.inactiveContentAlpha) }
        let cy = bounds.midY
        switch kind {
        case .apps:
            Icon.appsGrid(color: p.icon).draw(in: NSRect(x: bounds.midX - 8, y: cy - 8, width: 16, height: 16))
            return
        case .overflow:
            Icon.draw(Icon.overflow, in: NSRect(x: bounds.midX - 8, y: cy - 8, width: 16, height: 16), color: p.icon)
            return
        default: break
        }
        let iconRect = title.isEmpty ? NSRect(x: bounds.midX - 8, y: cy - 8, width: 16, height: 16) : NSRect(x: 7, y: cy - 8, width: 16, height: 16)
        switch kind {
        case .bookmark(let n):
            if let img = FaviconStore.shared.image(for: n.urlValue) {
                img.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            } else {
                Icon.defaultFavicon(color: p.icon).draw(in: iconRect)
            }
        default:
            Icon.draw(Icon.folder, in: iconRect, color: p.icon)
        }
        guard !title.isEmpty else { return }
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: p.bookmarkText, .paragraphStyle: para]
        let s = NSAttributedString(string: title, attributes: attrs)
        let h = s.size().height
        s.draw(with: NSRect(x: iconRect.maxX + 6, y: cy - h / 2, width: bounds.width - iconRect.maxX - 6 - 8, height: h),
               options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        needsDisplay = true
        mouseDownPoint = event.locationInWindow
        switch kind {
        case .folder, .apps, .overflow, .allBookmarks:
            pressed = false
            bar?.showMenu(for: self)
            needsDisplay = true
        default: break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard case .bookmark(let n) = kind, let start = mouseDownPoint else {
            if case .folder(let n) = kind, let start = mouseDownPoint, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 {
                beginDrag(n, event)
            }
            return
        }
        if hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 {
            beginDrag(n, event)
        }
    }

    private func beginDrag(_ n: BookmarkNode, _ event: NSEvent) {
        mouseDownPoint = nil
        pressed = false
        needsDisplay = true
        let item = NSPasteboardItem()
        item.setString(n.id, forType: bookmarkDragType)
        if let u = n.url { item.setString(u, forType: .URL); item.setString(u, forType: .string) }
        let di = NSDraggingItem(pasteboardWriter: item)
        let img = NSImage(size: bounds.size, flipped: true) { _ in
            self.draw(self.bounds)
            return true
        }
        di.setDraggingFrame(bounds, contents: img)
        beginDraggingSession(with: [di], event: event, source: self)
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.move, .copy] : [.copy, .link]
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let wasPressed = pressed
        pressed = false
        mouseDownPoint = nil
        needsDisplay = true
        guard inside, wasPressed, case .bookmark(let n) = kind, let url = n.urlValue else { return }
        bar?.controller?.open(url, modifiers: event.modifierFlags)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        if case .bookmark(let n) = kind, let url = n.urlValue { bar?.controller?.openInNewTab(url, from: nil, foreground: false) }
        if case .folder(let n) = kind { bar?.openAll(n, newWindow: false) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let bar else { return }
        let menu = bar.contextMenu(for: self)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}

/// Row 3: bookmarks bar.
@MainActor
final class BookmarksBarView: NSView {
    weak var controller: BrowserWindowController?
    private var buttons: [BookmarkButton] = []
    private var overflowButton: BookmarkButton!
    private var allButton: BookmarkButton!
    private var appsButton: BookmarkButton!
    private let leftSeparator = ToolbarDivider()
    private let rightSeparator = ToolbarDivider()
    private var hiddenNodes: [BookmarkNode] = []
    private var dropIndicatorX: CGFloat?
    private let emptyLabel = NSTextField(labelWithString: "")

    var palette: Palette { controller?.palette ?? .light }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        appsButton = BookmarkButton(kind: .apps)
        overflowButton = BookmarkButton(kind: .overflow)
        allButton = BookmarkButton(kind: .allBookmarks)
        for b in [appsButton!, overflowButton!, allButton!] { b.bar = self; addSubview(b) }
        for s in [leftSeparator, rightSeparator] {
            s.paletteProvider = { [weak self] in self?.palette ?? .light }
            addSubview(s)
        }
        emptyLabel.font = NSFont.systemFont(ofSize: 12)
        emptyLabel.isHidden = true
        addSubview(emptyLabel)
        registerForDraggedTypes([bookmarkDragType, .URL, .string])
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .bookmarksChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(iconsChanged), name: .faviconsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .settingsChanged, object: nil)
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func iconsChanged() { buttons.forEach { $0.needsDisplay = true } }

    @objc func reload() {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = (BookmarkStore.shared.bar.children ?? []).map { n in
            let b = BookmarkButton(kind: n.isFolder ? .folder(n) : .bookmark(n))
            b.bar = self
            addSubview(b)
            return b
        }
        emptyLabel.stringValue = "For quick access, place your bookmarks here on the bookmarks bar."
        emptyLabel.textColor = palette.omniboxDim
        needsLayout = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        palette.toolbar.setFill()
        bounds.fill()
        if let x = dropIndicatorX {
            palette.accent.setFill()
            NSRect(x: x - 1, y: 4, width: 2, height: Metrics.bookmarkButtonHeight - 8).fill()
        }
    }

    override func layout() {
        super.layout()
        let h = Metrics.bookmarkButtonHeight
        let y: CGFloat = 0
        var x: CGFloat = 6
        let showApps = Settings.shared.showAppsShortcut
        appsButton.isHidden = !showApps
        leftSeparator.isHidden = !showApps
        if showApps {
            appsButton.frame = NSRect(x: x, y: y, width: 28, height: h)
            x += 28 + 8
            leftSeparator.frame = NSRect(x: x, y: y + (h - 16) / 2, width: 2, height: 16)
            x += 2 + 7
        }
        // Right side: All Bookmarks.
        let allW = allButton.preferredWidth
        allButton.frame = NSRect(x: bounds.width - 6 - allW, y: y, width: allW, height: h)
        rightSeparator.frame = NSRect(x: allButton.frame.minX - 9 - 2, y: y + (h - 16) / 2, width: 2, height: 16)
        let overflowRight = rightSeparator.frame.minX - 9
        let limitWithOverflow = overflowRight - 28 - 4

        hiddenNodes = []
        var fitAll = true
        var cx = x
        for b in buttons {
            let w = b.preferredWidth
            if cx + w > overflowRight { fitAll = false; break }
            cx += w + 4
        }
        cx = x
        for b in buttons {
            let w = b.preferredWidth
            let limit = fitAll ? overflowRight : limitWithOverflow
            if cx + w <= limit {
                b.isHidden = false
                b.frame = NSRect(x: cx, y: y, width: w, height: h)
                cx += w + 4
            } else {
                b.isHidden = true
                switch b.kind {
                case .bookmark(let n), .folder(let n): hiddenNodes.append(n)
                default: break
                }
            }
        }
        overflowButton.isHidden = hiddenNodes.isEmpty
        overflowButton.frame = NSRect(x: overflowRight - 28, y: y, width: 28, height: h)
        emptyLabel.isHidden = !buttons.isEmpty
        if !buttons.isEmpty { return }
        emptyLabel.sizeToFit()
        emptyLabel.frame.origin = NSPoint(x: x + 4, y: (h - emptyLabel.frame.height) / 2)
    }

    // MARK: Menus

    private func menu(for folder: BookmarkNode) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for c in folder.children ?? [] { menu.addItem(menuItem(for: c)) }
        if (folder.children ?? []).isEmpty {
            let e = NSMenuItem(title: "(empty)", action: nil, keyEquivalent: "")
            e.isEnabled = false
            menu.addItem(e)
        }
        return menu
    }

    func menuItem(for n: BookmarkNode) -> NSMenuItem {
        let item = NSMenuItem(title: n.title.isEmpty ? (n.url ?? "") : String(n.title.prefix(70)), action: nil, keyEquivalent: "")
        if n.isFolder {
            item.image = Icon.image(Icon.folder, size: 16, color: palette.isDark ? .white : NSColor(hex: 0x474747))
            item.submenu = menu(for: n)
        } else {
            item.image = (FaviconStore.shared.image(for: n.urlValue) ?? Icon.defaultFavicon(color: NSColor(hex: 0x5E5E5E))).resized(16)
            item.action = #selector(openMenuBookmark(_:))
            item.target = self
            item.representedObject = n
            item.toolTip = n.url
        }
        return item
    }

    @objc private func openMenuBookmark(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? BookmarkNode, let url = n.urlValue else { return }
        controller?.open(url, modifiers: NSApp.currentEvent?.modifierFlags ?? [])
    }

    func showMenu(for button: BookmarkButton) {
        let menu: NSMenu
        switch button.kind {
        case .folder(let n): menu = self.menu(for: n)
        case .overflow:
            menu = NSMenu()
            for n in hiddenNodes { menu.addItem(menuItem(for: n)) }
        case .allBookmarks:
            menu = NSMenu()
            let store = BookmarkStore.shared
            let barItem = NSMenuItem(title: "Bookmarks bar", action: nil, keyEquivalent: "")
            barItem.image = Icon.image(Icon.folder, size: 16, color: NSColor(hex: 0x474747))
            barItem.submenu = self.menu(for: store.bar)
            menu.addItem(barItem)
            for c in store.other.children ?? [] { menu.addItem(menuItem(for: c)) }
            menu.addItem(.separator())
            let manager = NSMenuItem(title: "Bookmark Manager", action: #selector(BrowserWindowController.showBookmarkManager(_:)), keyEquivalent: "")
            manager.target = controller
            menu.addItem(manager)
        case .apps:
            menu = NSMenu()
            for (title, page, icon) in [("History", "history", Icon.history), ("Downloads", "downloads", Icon.fileDownload),
                                        ("Bookmarks", "bookmarks", Icon.star), ("Extensions", "extensions", Icon.extensions),
                                        ("Settings", "settings", Icon.settings)] {
                let item = NSMenuItem(title: title, action: #selector(openInternal(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = page
                item.image = Icon.template(icon)
                menu.addItem(item)
            }
        default: return
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
    }

    @objc private func openInternal(_ sender: NSMenuItem) {
        guard let page = sender.representedObject as? String else { return }
        controller?.openSingleton(InternalScheme.url(page))
    }

    func openAll(_ folder: BookmarkNode, newWindow: Bool, incognito: Bool = false) {
        let urls = folder.allURLs.compactMap(\.urlValue)
        guard !urls.isEmpty, let controller else { return }
        let go = {
            if newWindow || incognito {
                let c = BrowserWindowController.newWindow(isPrivate: incognito, urls: urls)
                c.showWindow(nil)
            } else {
                for u in urls { controller.openInNewTab(u, from: nil, foreground: false) }
            }
        }
        if urls.count > 15 {
            Dialogs.confirm("Open \(urls.count) tabs?", "Chromari will open \(urls.count) tabs.", ok: "Open", window: window) { if $0 { go() } }
        } else { go() }
    }

    func contextMenu(for button: BookmarkButton) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ block: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
            let target = BlockMenuTarget(block)
            item.target = target
            item.representedObject = target
            menu.addItem(item)
        }
        let store = BookmarkStore.shared
        switch button.kind {
        case .bookmark(let n):
            if let url = n.urlValue {
                add("Open in New Tab") { [weak self] in self?.controller?.openInNewTab(url, from: nil, foreground: false) }
                add("Open in New Window") { [weak self] in self?.controller?.openInNewWindow(url, isPrivate: false) }
                add("Open in Incognito Window") { [weak self] in self?.controller?.openInNewWindow(url, isPrivate: true) }
            }
            menu.addItem(.separator())
            add("Edit…") { [weak self] in self?.edit(n) }
            add("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(n.url ?? "", forType: .string)
            }
            add("Delete") { store.remove(n) }
        case .folder(let n):
            let count = n.allURLs.count
            add("Open All (\(count))") { [weak self] in self?.openAll(n, newWindow: false) }
            add("Open All in New Window") { [weak self] in self?.openAll(n, newWindow: true) }
            add("Open All in Incognito Window") { [weak self] in self?.openAll(n, newWindow: true, incognito: true) }
            menu.addItem(.separator())
            add("Rename…") { [weak self] in self?.edit(n) }
            add("Delete") { store.remove(n) }
        default: break
        }
        menu.addItem(.separator())
        add("Add Page…") { [weak self] in self?.addPage() }
        add("Add Folder…") { [weak self] in self?.addFolder() }
        menu.addItem(.separator())
        add("Bookmark Manager") { [weak self] in self?.controller?.showBookmarkManager(nil) }
        let showBar = NSMenuItem(title: "Show Bookmarks Bar", action: #selector(BrowserWindowController.toggleBookmarksBar(_:)), keyEquivalent: "")
        showBar.target = controller
        showBar.state = Settings.shared.showBookmarksBar ? .on : .off
        menu.addItem(showBar)
        let showApps = NSMenuItem(title: "Show Shortcuts Button", action: nil, keyEquivalent: "")
        let t = BlockMenuTarget { Settings.shared.showAppsShortcut.toggle() }
        showApps.target = t
        showApps.action = #selector(BlockMenuTarget.run(_:))
        showApps.representedObject = t
        showApps.state = Settings.shared.showAppsShortcut ? .on : .off
        menu.addItem(showApps)
        return menu
    }

    private func edit(_ n: BookmarkNode) {
        let a = NSAlert()
        a.messageText = n.isFolder ? "Rename folder" : "Edit bookmark"
        let name = NSTextField(string: n.title)
        let url = NSTextField(string: n.url ?? "")
        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 340, height: n.isFolder ? 24 : 56))
        stack.orientation = .vertical
        for f in n.isFolder ? [name] : [name, url] {
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: 340).isActive = true
            stack.addArrangedSubview(f)
        }
        a.accessoryView = stack
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = name
        a.beginSheetModal(for: window!) { r in
            guard r == .alertFirstButtonReturn else { return }
            let newURL = n.isFolder ? nil : (URLFixer.fix(url.stringValue)?.absoluteString ?? url.stringValue)
            BookmarkStore.shared.update(n, title: name.stringValue, url: newURL)
        }
    }

    private func addPage() {
        let a = NSAlert()
        a.messageText = "Add bookmark"
        let name = NSTextField(string: controller?.activeTab?.title ?? "")
        let url = NSTextField(string: controller?.activeTab?.url?.absoluteString ?? "")
        name.placeholderString = "Name"
        url.placeholderString = "URL"
        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 340, height: 56))
        stack.orientation = .vertical
        for f in [name, url] {
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: 340).isActive = true
            stack.addArrangedSubview(f)
        }
        a.accessoryView = stack
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window!) { r in
            guard r == .alertFirstButtonReturn, let u = URLFixer.fix(url.stringValue) else { return }
            BookmarkStore.shared.add(title: name.stringValue, url: u.absoluteString)
        }
    }

    private func addFolder() {
        let a = NSAlert()
        a.messageText = "New folder"
        let name = NSTextField(string: "New folder")
        name.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        a.accessoryView = name
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window!) { r in
            guard r == .alertFirstButtonReturn else { return }
            BookmarkStore.shared.add(title: name.stringValue, url: nil)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        let addPage = NSMenuItem(title: "Add Page…", action: #selector(addPageAction), keyEquivalent: "")
        addPage.target = self
        let addFolder = NSMenuItem(title: "Add Folder…", action: #selector(addFolderAction), keyEquivalent: "")
        addFolder.target = self
        let showBar = NSMenuItem(title: "Show Bookmarks Bar", action: #selector(BrowserWindowController.toggleBookmarksBar(_:)), keyEquivalent: "")
        showBar.target = controller
        showBar.state = .on
        menu.items = [addPage, addFolder, .separator(), showBar]
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func addPageAction() { addPage() }
    @objc private func addFolderAction() { addFolder() }

    // MARK: Drag & drop

    private func dropIndex(at x: CGFloat) -> (Int, CGFloat) {
        let visible = buttons.filter { !$0.isHidden }
        var idx = 0
        var indicator = (visible.first?.frame.minX ?? (appsButton.isHidden ? 6 : 50)) - 2
        for (i, b) in visible.enumerated() {
            if x > b.frame.midX { idx = i + 1; indicator = b.frame.maxX + 2 }
        }
        return (idx, indicator)
    }

    private func folderButton(at p: NSPoint) -> BookmarkNode? {
        for b in buttons where !b.isHidden {
            if case .folder(let n) = b.kind, b.frame.insetBy(dx: 8, dy: 0).contains(p) { return n }
        }
        return nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let p = convert(sender.draggingLocation, from: nil)
        let (_, x) = dropIndex(at: p.x)
        dropIndicatorX = folderButton(at: p) == nil ? x : nil
        needsDisplay = true
        return sender.draggingPasteboard.string(forType: bookmarkDragType) != nil ? .move : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropIndicatorX = nil; needsDisplay = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropIndicatorX = nil
        needsDisplay = true
        let pb = sender.draggingPasteboard
        let p = convert(sender.draggingLocation, from: nil)
        let store = BookmarkStore.shared
        let (idx, _) = dropIndex(at: p.x)
        let targetFolder = folderButton(at: p)
        if let id = pb.string(forType: bookmarkDragType), let n = store.node(id: id) {
            if let f = targetFolder, f !== n { store.move(n, to: f, index: f.children?.count ?? 0) }
            else { store.move(n, to: store.bar, index: idx) }
            return true
        }
        if let s = pb.string(forType: .URL) ?? pb.string(forType: .string), let u = URLFixer.fix(s) {
            let title = pb.string(forType: NSPasteboard.PasteboardType("public.url-name")) ?? u.displayHost
            store.add(title: title, url: u.absoluteString, to: targetFolder ?? store.bar, at: targetFolder == nil ? idx : nil)
            return true
        }
        return false
    }
}

/// Lets menu items run closures.
final class BlockMenuTarget: NSObject {
    let block: () -> Void
    init(_ block: @escaping () -> Void) { self.block = block }
    @objc func run(_ sender: Any?) { block() }
}

extension NSImage {
    func resized(_ side: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            self.draw(in: r)
            return true
        }
    }
}
