import WebKit

private func label(_ s: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.font = NSFont.systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    return l
}

private func pillButton(_ title: String, primary: Bool, target: AnyObject, action: Selector) -> NSButton {
    let b = NSButton(title: title, target: target, action: action)
    b.bezelStyle = .push
    b.controlSize = .large
    if primary { b.keyEquivalent = "\r"; b.bezelColor = NSColor(hex: 0x0B57D0) }
    return b
}

// MARK: - Bookmark added bubble (star)

@MainActor
final class BookmarkBubbleController: NSViewController, NSTextFieldDelegate {
    let node: BookmarkNode
    let isNew: Bool
    weak var popover: NSPopover?
    private let name = NSTextField()
    private let folder = NSPopUpButton(frame: .zero, pullsDown: false)
    private var folders: [BookmarkNode] = []

    init(node: BookmarkNode, isNew: Bool) {
        self.node = node
        self.isNew = isNew
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 170))
        let title = label(isNew ? "Bookmark added" : "Edit bookmark", size: 15, weight: .medium)
        name.stringValue = node.title
        name.delegate = self
        let store = BookmarkStore.shared
        let parent = store.parent(of: node)
        for (f, depth) in store.allFolders() {
            folders.append(f)
            folder.addItem(withTitle: String(repeating: "    ", count: depth) + f.title)
            if f === parent { folder.selectItem(at: folders.count - 1) }
        }
        let nameLabel = label("Name", size: 12, color: .secondaryLabelColor)
        let folderLabel = label("Folder", size: 12, color: .secondaryLabelColor)
        let remove = pillButton("Remove", primary: false, target: self, action: #selector(removeBookmark))
        let done = pillButton("Done", primary: true, target: self, action: #selector(doneAction))
        for x in [title, nameLabel, name, folderLabel, folder, remove, done] as [NSView] {
            x.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(x)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: v.topAnchor, constant: 18),
            title.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 20),
            nameLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 16),
            nameLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            nameLabel.widthAnchor.constraint(equalToConstant: 50),
            name.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            name.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 8),
            name.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -20),
            folderLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 18),
            folderLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            folderLabel.widthAnchor.constraint(equalToConstant: 50),
            folder.centerYAnchor.constraint(equalTo: folderLabel.centerYAnchor),
            folder.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            folder.trailingAnchor.constraint(equalTo: name.trailingAnchor),
            done.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -20),
            done.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -16),
            remove.trailingAnchor.constraint(equalTo: done.leadingAnchor, constant: -10),
            remove.centerYAnchor.constraint(equalTo: done.centerYAnchor),
        ])
        view = v
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(name)
        name.currentEditor()?.selectAll(nil)
    }

    private func apply() {
        let store = BookmarkStore.shared
        if name.stringValue != node.title { store.update(node, title: name.stringValue, url: nil) }
        let i = folder.indexOfSelectedItem
        if i >= 0, i < folders.count, store.parent(of: node) !== folders[i] {
            store.move(node, to: folders[i], index: folders[i].children?.count ?? 0)
        }
    }

    @objc private func doneAction() { apply(); popover?.close() }
    @objc private func removeBookmark() { BookmarkStore.shared.remove(node); popover?.close() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { doneAction(); return true }
        return false
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if BookmarkStore.shared.node(id: node.id) != nil { apply() }
    }
}

// MARK: - Zoom bubble

@MainActor
final class ZoomBubbleController: NSViewController {
    let tab: Tab
    weak var browser: BrowserWindowController?
    private let pct = NSTextField(labelWithString: "")

    init(tab: Tab, browser: BrowserWindowController) {
        self.tab = tab
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 56))
        pct.font = NSFont.systemFont(ofSize: 14)
        let minus = NSButton(title: "−", target: self, action: #selector(out))
        let plus = NSButton(title: "+", target: self, action: #selector(inn))
        let reset = NSButton(title: "Reset", target: self, action: #selector(resetZoom))
        for b in [minus, plus] { b.bezelStyle = .circular; b.font = NSFont.systemFont(ofSize: 16) }
        reset.bezelStyle = .push
        let stack = NSStackView(views: [pct, minus, plus, reset])
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -14),
            pct.widthAnchor.constraint(equalToConstant: 60),
        ])
        view = v
        update()
    }

    private func update() { pct.stringValue = "\(Int(round(tab.zoom * 100)))%" }
    @objc private func out() { browser?.zoomOut(nil); update() }
    @objc private func inn() { browser?.zoomIn(nil); update() }
    @objc private func resetZoom() { browser?.actualSize(nil); update() }
}

// MARK: - Page info bubble

@MainActor
final class PageInfoBubbleController: NSViewController {
    let tab: Tab
    init(tab: Tab) { self.tab = tab; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 150))
        let host = tab.url?.host ?? tab.url?.absoluteString ?? ""
        let title = label(host, size: 15, weight: .medium)
        let status: String
        let detail: String
        switch tab.security {
        case .secure: status = "Connection is secure"; detail = "Your information (for example, passwords or credit card numbers) is private when it is sent to this site."
        case .insecure: status = "Your connection to this site is not secure"; detail = "You should not enter any sensitive information on this site (for example, passwords or credit cards), because it could be stolen by attackers."
        case .certError: status = "Your connection to this site is not secure"; detail = "This site’s certificate is not trusted. You chose to proceed anyway."
        case .internalPage: status = "You’re viewing a secure Chromari page"; detail = ""
        case .file: status = "You’re viewing a local or shared file"; detail = ""
        case .extensionPage: status = "You’re viewing an extension page"; detail = ""
        case .none: status = ""; detail = ""
        }
        let s = label(status, size: 13, weight: .medium, color: tab.security == .insecure || tab.security == .certError ? NSColor(hex: 0xB3261E) : .labelColor)
        let d = NSTextField(wrappingLabelWithString: detail)
        d.font = NSFont.systemFont(ofSize: 12)
        d.textColor = .secondaryLabelColor
        let cookies = NSButton(title: "Cookies and site data", target: self, action: #selector(openSettings))
        cookies.isBordered = false
        cookies.contentTintColor = NSColor(hex: 0x0B57D0)
        let stack = NSStackView(views: [title, s, d, cookies])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: v.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -18),
            stack.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -14),
            d.widthAnchor.constraint(equalToConstant: 304),
        ])
        view = v
    }

    @objc private func openSettings() { tab.controller?.openSingleton(URL(string: "\(InternalScheme.name)://settings#privacy")!) }
}

// MARK: - Tab search

@MainActor
final class TabSearchController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    weak var browser: BrowserWindowController?
    weak var popover: NSPopover?
    private let search = NSSearchField()
    private let table = NSTableView()
    private var rows: [(tab: Tab?, closed: ClosedTabEntry?, browser: BrowserWindowController?)] = []

    init(browser: BrowserWindowController) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 420))
        search.placeholderString = "Search tabs"
        search.delegate = self
        search.translatesAutoresizingMaskIntoConstraints = false
        let col = NSTableColumn(identifier: .init("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 44
        table.dataSource = self
        table.delegate = self
        table.style = .plain
        table.backgroundColor = .clear
        table.target = self
        table.action = #selector(clicked)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(search)
        v.addSubview(scroll)
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: v.topAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 12),
            search.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -8),
        ])
        view = v
        reload()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(search)
    }

    private func reload() {
        let q = search.stringValue.lowercased()
        rows = []
        for c in BrowserWindowController.all where c.isPrivate == browser?.isPrivate {
            for t in c.tabs.sorted(by: { $0.lastActivated > $1.lastActivated }) {
                if q.isEmpty || t.title.lowercased().contains(q) || (t.url?.absoluteString.lowercased().contains(q) ?? false) {
                    rows.append((t, nil, c))
                }
            }
        }
        if browser?.isPrivate == false {
            for e in SessionStore.shared.closedTabs.prefix(8) where q.isEmpty || e.title.lowercased().contains(q) || e.url.absoluteString.lowercased().contains(q) {
                rows.append((nil, e, nil))
            }
        }
        table.reloadData()
        if !rows.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
    }

    func controlTextDidChange(_ obj: Notification) { reload() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)):
            table.selectRowIndexes([min(rows.count - 1, table.selectedRow + 1)], byExtendingSelection: false)
            table.scrollRowToVisible(table.selectedRow); return true
        case #selector(NSResponder.moveUp(_:)):
            table.selectRowIndexes([max(0, table.selectedRow - 1)], byExtendingSelection: false)
            table.scrollRowToVisible(table.selectedRow); return true
        case #selector(NSResponder.insertNewline(_:)):
            activate(table.selectedRow); return true
        default: return false
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let cell = NSView()
        let icon = NSImageView()
        let title = label(r.tab?.title ?? r.closed?.title ?? "", size: 13)
        let sub = label(r.tab != nil ? (r.tab!.url?.displayHost ?? "") : "Recently closed · \(r.closed?.url.displayHost ?? "")", size: 11, color: .secondaryLabelColor)
        if let t = r.tab { icon.image = t.favicon ?? Icon.defaultFavicon(color: .gray) }
        else if let c = r.closed { icon.image = FaviconStore.shared.image(for: c.url) ?? Icon.defaultFavicon(color: .gray) }
        for v in [icon, title, sub] { v.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            title.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -12),
            title.topAnchor.constraint(equalTo: cell.topAnchor, constant: 5),
            sub.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -12),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
        ])
        return cell
    }

    @objc private func clicked() { activate(table.clickedRow) }

    private func activate(_ row: Int) {
        guard row >= 0, row < rows.count else { return }
        let r = rows[row]
        popover?.close()
        if let t = r.tab, let c = r.browser {
            c.select(t)
            c.window?.makeKeyAndOrderFront(nil)
        } else if let e = r.closed, let b = browser {
            SessionStore.shared.reopen(e, in: b)
        }
    }
}

// MARK: - The ⋮ menu

@MainActor
enum AppMenuBuilder {
    static func menu(for b: BrowserWindowController) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = true
        func item(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, icon: String? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = b
            if let icon { i.image = Icon.template(icon) }
            return i
        }
        m.addItem(item("New tab", #selector(BrowserWindowController.newTab(_:)), "t", icon: "new_tab_refresh_old"))
        m.addItem(item("New window", #selector(BrowserWindowController.newWindow(_:)), "n", icon: "new_tab_refresh_old"))
        m.addItem(item("New Incognito window", #selector(BrowserWindowController.newIncognitoWindow(_:)), "n", [.command, .shift], icon: Icon.incognito))
        m.addItem(.separator())

        let history = item("History", #selector(BrowserWindowController.showHistory(_:)), icon: Icon.history)
        let hsub = NSMenu()
        hsub.addItem(item("History", #selector(BrowserWindowController.showHistory(_:)), "y"))
        hsub.addItem(item("Reopen closed tab", #selector(BrowserWindowController.reopenClosedTab(_:)), "t", [.command, .shift]))
        history.submenu = hsub
        m.addItem(history)
        m.addItem(item("Downloads", #selector(BrowserWindowController.showDownloads(_:)), "j", [.command, .shift], icon: Icon.fileDownload))

        let bm = item("Bookmarks", #selector(BrowserWindowController.showBookmarkManager(_:)), icon: Icon.star)
        let bsub = NSMenu()
        bsub.addItem(item("Bookmark this tab…", #selector(BrowserWindowController.bookmarkThisTab(_:)), "d"))
        bsub.addItem(item("Bookmark all tabs…", #selector(BrowserWindowController.bookmarkAllTabs(_:)), "d", [.command, .shift]))
        bsub.addItem(item("Show bookmarks bar", #selector(BrowserWindowController.toggleBookmarksBar(_:)), "b", [.command, .shift]))
        bsub.addItem(item("Bookmark manager", #selector(BrowserWindowController.showBookmarkManager(_:)), "b", [.command, .option]))
        bm.submenu = bsub
        m.addItem(bm)

        let ext = item("Extensions", #selector(BrowserWindowController.showExtensions(_:)), icon: Icon.extensions)
        m.addItem(ext)
        m.addItem(item("Delete browsing data…", #selector(BrowserWindowController.showClearBrowsingData(_:)), "\u{8}", [.command, .shift], icon: "trash_can_refresh_old"))
        m.addItem(.separator())

        // Zoom row.
        let zoom = NSMenuItem()
        zoom.view = ZoomMenuRow(browser: b)
        m.addItem(zoom)
        m.addItem(.separator())

        m.addItem(item("Print…", #selector(BrowserWindowController.printPage(_:)), "p"))
        m.addItem(item("Find…", #selector(BrowserWindowController.showFind(_:)), "f", icon: Icon.findInPage))
        let more = item("More tools", #selector(BrowserWindowController.showDevTools(_:)), icon: "toolbar_chrome_refresh_old")
        let msub = NSMenu()
        msub.addItem(item("Save page as…", #selector(BrowserWindowController.savePageAs(_:)), "s"))
        msub.addItem(.separator())
        msub.addItem(item("View page source", #selector(BrowserWindowController.viewSource(_:)), "u", [.command, .option]))
        msub.addItem(item("Developer tools", #selector(BrowserWindowController.showDevTools(_:)), "i", [.command, .option]))
        msub.addItem(item("JavaScript console", #selector(BrowserWindowController.showJSConsole(_:)), "j", [.command, .option]))
        more.submenu = msub
        m.addItem(more)
        m.addItem(.separator())
        m.addItem(item("Settings", #selector(BrowserWindowController.showSettings(_:)), ",", icon: Icon.settings))
        let quit = NSMenuItem(title: "Quit Chromari", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        m.addItem(quit)
        return m
    }
}

@MainActor
final class ZoomMenuRow: NSView {
    weak var browser: BrowserWindowController?
    private let pct = NSTextField(labelWithString: "")

    init(browser: BrowserWindowController) {
        self.browser = browser
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 30))
        let title = NSTextField(labelWithString: "Zoom")
        title.font = NSFont.menuFont(ofSize: 0)
        let minus = NSButton(title: "−", target: self, action: #selector(out))
        let plus = NSButton(title: "+", target: self, action: #selector(inn))
        let full = NSButton(image: Icon.template("fullscreen_refresh_old"), target: self, action: #selector(fullscreen))
        for b in [minus, plus, full] { b.bezelStyle = .accessoryBarAction; b.isBordered = false; b.font = NSFont.systemFont(ofSize: 15) }
        pct.alignment = .center
        pct.font = NSFont.menuFont(ofSize: 0)
        for v in [title, minus, pct, plus, full] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            full.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            full.centerYAnchor.constraint(equalTo: centerYAnchor),
            plus.trailingAnchor.constraint(equalTo: full.leadingAnchor, constant: -14),
            plus.centerYAnchor.constraint(equalTo: centerYAnchor),
            pct.trailingAnchor.constraint(equalTo: plus.leadingAnchor, constant: -4),
            pct.centerYAnchor.constraint(equalTo: centerYAnchor),
            pct.widthAnchor.constraint(equalToConstant: 50),
            minus.trailingAnchor.constraint(equalTo: pct.leadingAnchor, constant: -4),
            minus.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        update()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func update() { pct.stringValue = "\(Int(round((browser?.activeTab?.zoom ?? 1) * 100)))%" }
    @objc private func out() { browser?.zoomOut(nil); update() }
    @objc private func inn() { browser?.zoomIn(nil); update() }
    @objc private func fullscreen() {
        enclosingMenuItem?.menu?.cancelTracking()
        browser?.window?.toggleFullScreen(nil)
    }
}
