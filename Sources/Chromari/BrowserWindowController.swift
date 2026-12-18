import WebKit
import UniformTypeIdentifiers

@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    // MARK: Registry

    private(set) static var all: [BrowserWindowController] = []

    static var current: BrowserWindowController? {
        if let w = NSApp.keyWindow ?? NSApp.mainWindow, let c = all.first(where: { $0.window === w }) { return c }
        return all.first { !$0.isPopup } ?? all.first
    }

    static func windowWithTabStrip(at screenPoint: NSPoint, excluding: BrowserWindowController) -> BrowserWindowController? {
        for c in all where c !== excluding && !c.isPopup {
            guard let w = c.window, w.isVisible, !w.isMiniaturized else { continue }
            let stripInWindow = c.tabStrip.convert(c.tabStrip.bounds, to: nil)
            if w.convertToScreen(stripInWindow).insetBy(dx: 0, dy: -10).contains(screenPoint) { return c }
        }
        return nil
    }

    @discardableResult
    static func newWindow(isPrivate: Bool, urls: [URL], frame: NSRect? = nil, show: Bool = true) -> BrowserWindowController {
        let c = BrowserWindowController(isPrivate: isPrivate, isPopup: false, frame: frame)
        if urls.isEmpty {
            c.newTab(url: nil, activate: true)
        } else {
            for (i, u) in urls.enumerated() { c.newTab(url: u, activate: i == 0) }
        }
        if show { c.showWindow(nil) }
        return c
    }

    // MARK: State

    let isPrivate: Bool
    let isPopup: Bool
    private(set) var tabs: [Tab] = []
    private(set) var activeTab: Tab?
    private(set) var palette: Palette = .light

    let root = BrowserRootView()
    let tabStrip = TabStripView()
    let popupTitle = PopupTitleView()
    let toolbar = ToolbarView(frame: .zero)
    let bookmarksBar = BookmarksBarView(frame: .zero)
    let content = ContentContainerView()
    let findBar = FindBarView(frame: .zero)
    let statusBubble = StatusBubbleView(frame: .zero)
    private var findVisible = false
    private var downloadPopover: NSPopover?
    private var observers: [NSObjectProtocol] = []
    private var windowClosing = false

    var profile: WebProfile { isPrivate ? .incognito : .normal }

    init(isPrivate: Bool, isPopup: Bool, frame: NSRect?) {
        self.isPrivate = isPrivate
        self.isPopup = isPopup
        let rect = frame ?? Self.defaultFrame()
        let w = BrowserWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: w)
        w.browser = self
        w.delegate = self
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.titlebarSeparatorStyle = .none
        w.isMovableByWindowBackground = false
        w.isReleasedWhenClosed = false
        w.tabbingMode = .disallowed
        w.collectionBehavior.insert(.fullScreenPrimary)
        w.minSize = NSSize(width: isPopup ? 250 : 500, height: isPopup ? 150 : 300)
        w.setFrame(rect, display: false)
        w.trafficLightHeight = isPopup ? 28 : Metrics.tabStripHeight

        root.controller = self
        tabStrip.controller = self
        popupTitle.controller = self
        toolbar.controller = self
        toolbar.isPopupMode = isPopup
        toolbar.omnibox.readOnly = isPopup
        bookmarksBar.controller = self
        content.controller = self
        findBar.controller = self
        statusBubble.controller = self
        w.contentView = root
        w.ensureTitlebarAbove()
        if isPopup { root.addSubview(popupTitle) } else { root.addSubview(tabStrip) }
        root.addSubview(toolbar)
        root.addSubview(bookmarksBar)
        root.addSubview(content)
        content.addSubview(statusBubble)
        findBar.isHidden = true
        content.addSubview(findBar)
        wireToolbar()
        appearanceChanged()
        Self.all.insert(self, at: 0)
        observers.append(NotificationCenter.default.addObserver(forName: .settingsChanged, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { self?.settingsChanged(n.userInfo?["key"] as? String) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .faviconsChanged, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                let host = n.userInfo?["host"] as? String
                self?.tabs.forEach { $0.faviconsChanged(host: host) }
                self?.toolbar.omnibox.needsDisplay = true
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .bookmarksChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.toolbar.omnibox.needsDisplay = true }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .downloadsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDownloadButton() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .extensionsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshExtensionButtons() }
        })
        if let ec = ExtensionManager.shared.controller { ec.didOpenWindow(self) }
        refreshExtensionButtons()
        updateDownloadButton()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        if let t = activeTab, t.isNewTabPage, !isPopup, t.url?.isInternal != true {
            toolbar.omnibox.focus(selectAll: true)
        }
    }

    static func defaultFrame() -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let front = current?.window, !front.styleMask.contains(.fullScreen) {
            var f = front.frame
            f.origin.x += 24
            f.origin.y -= 24
            if screen.contains(f) { return f }
        }
        let w = min(screen.width - 40, max(1000, screen.width * 0.82))
        let h = min(screen.height - 20, max(700, screen.height * 0.88))
        return NSRect(x: screen.midX - w / 2, y: screen.midY - h / 2, width: w, height: h)
    }

    // MARK: Layout

    var chromeHeight: CGFloat {
        if isPopup { return 28 + Metrics.toolbarHeight }
        return Metrics.tabStripHeight + Metrics.toolbarHeight + (showsBookmarksBar ? Metrics.bookmarkBarHeight : 0)
    }

    var contentTop: CGFloat { chromeHeight + 1 }

    private var showsBookmarksBar: Bool {
        if isPopup { return false }
        return Settings.shared.showBookmarksBar
    }

    func layoutChrome() {
        let b = root.bounds
        var y: CGFloat = 0
        if isPopup {
            popupTitle.frame = NSRect(x: 0, y: 0, width: b.width, height: 28)
            y = 28
        } else {
            let fullscreen = window?.styleMask.contains(.fullScreen) ?? false
            tabStrip.leadingX = fullscreen ? 8 : 92
            tabStrip.frame = NSRect(x: 0, y: 0, width: b.width, height: Metrics.tabStripHeight)
            y = Metrics.tabStripHeight
        }
        toolbar.frame = NSRect(x: 0, y: y, width: b.width, height: Metrics.toolbarHeight)
        y += Metrics.toolbarHeight
        bookmarksBar.isHidden = !showsBookmarksBar
        if showsBookmarksBar {
            bookmarksBar.frame = NSRect(x: 0, y: y, width: b.width, height: Metrics.bookmarkBarHeight)
            y += Metrics.bookmarkBarHeight
        }
        content.frame = NSRect(x: 0, y: y + 1, width: b.width, height: max(0, b.height - y - 1))
        root.needsDisplay = true
    }

    func layoutContent() {
        let b = content.bounds
        activeTab?.webView.frame = b
        let fw: CGFloat = min(380, b.width - 24)
        findBar.frame = NSRect(x: b.width - fw - 16, y: 6, width: fw, height: 48)
        let sw = min(statusBubble.idealWidth, max(200, b.width / 3))
        statusBubble.frame = NSRect(x: statusBubble.onRight ? b.width - sw : 0, y: b.height - 24, width: sw, height: 24)
    }

    func appearanceChanged() {
        guard let w = window else { return }
        palette = Theme.palette(for: w.effectiveAppearance, isPrivate: isPrivate)
        w.appearance = isPrivate ? NSAppearance(named: .darkAqua) : (Settings.shared.theme == "light" ? NSAppearance(named: .aqua) : Settings.shared.theme == "dark" ? NSAppearance(named: .darkAqua) : nil)
        w.backgroundColor = palette.frame
        root.needsDisplay = true
        tabStrip.needsDisplay = true
        popupTitle.needsDisplay = true
        toolbar.refreshAll()
        bookmarksBar.reload()
        findBar.needsLayout = true
        findBar.needsDisplay = true
        statusBubble.needsDisplay = true
        for t in tabs { t.webView.underPageBackgroundColor = palette.isDark ? NSColor(hex: 0x202124) : .white }
    }

    private func settingsChanged(_ key: String?) {
        switch key {
        case "showBookmarksBar", "showAppsShortcut":
            root.needsLayout = true
            layoutChrome()
            layoutContent()
            bookmarksBar.needsLayout = true
        case "theme": appearanceChanged()
        case "showHomeButton": toolbar.needsLayout = true
        case "searchEngine", "showFullURLs", "newTabPage": toolbar.omnibox.refresh()
        case "profileName", "profileImagePath": updateAvatar()
        case "pinnedExtensions": refreshExtensionButtons()
        case "autoplay", "httpsUpgrade", "safeBrowsing", "blockPopups": profile.dropSpare()
        default: break
        }
    }

    // MARK: Toolbar wiring

    private func wireToolbar() {
        toolbar.back.onClick = { [weak self] e in self?.navigateHistory(back: true, event: e) }
        toolbar.forward.onClick = { [weak self] e in self?.navigateHistory(back: false, event: e) }
        toolbar.back.menuProvider = { [weak self] in self?.historyMenu(back: true) }
        toolbar.forward.menuProvider = { [weak self] in self?.historyMenu(back: false) }
        toolbar.reload.onClick = { [weak self] e in
            guard let self, let t = self.activeTab else { return }
            if t.isLoading && !(t.webView.url?.isInternal ?? false) { t.webView.stopLoading(); return }
            if e.buttonNumber == 2 || e.modifierFlags.contains(.command), let u = t.url {
                self.openInNewTab(u, from: t, foreground: false)
            } else {
                t.reload(fromOrigin: e.modifierFlags.contains(.shift))
            }
        }
        toolbar.reload.menuProvider = { [weak self] in
            let m = NSMenu()
            let items: [(String, Selector)] = [("Normal Reload", #selector(BrowserWindowController.reloadPage(_:))),
                                               ("Hard Reload", #selector(BrowserWindowController.forceReload(_:))),
                                               ("Empty Cache and Hard Reload", #selector(BrowserWindowController.emptyCacheAndReload(_:)))]
            for (t, s) in items { let i = NSMenuItem(title: t, action: s, keyEquivalent: ""); i.target = self; m.addItem(i) }
            return m
        }
        toolbar.home.onClick = { [weak self] _ in self?.goHome(nil) }
        toolbar.menuButton.onClick = { [weak self] _ in self?.showAppMenu() }
        toolbar.avatarButton.onClick = { [weak self] _ in self?.showProfileMenu() }
        toolbar.extensionsButton.onClick = { [weak self] _ in
            guard let self else { return }
            let m = ExtensionManager.shared.extensionsMenu(for: self)
            m.popUp(positioning: nil, at: NSPoint(x: 0, y: self.toolbar.extensionsButton.bounds.maxY + 4), in: self.toolbar.extensionsButton)
        }
        toolbar.downloadButton.onClick = { [weak self] _ in self?.toggleDownloadBubble() }
        toolbar.mediaButton.onClick = { [weak self] _ in self?.showMediaMenu() }
        updateAvatar()
    }

    private func updateAvatar() {
        toolbar.avatarButton.image = Avatar.image(diameter: 20, isPrivate: isPrivate, palette: palette)
        toolbar.avatarButton.toolTipText = isPrivate ? "Incognito" : Settings.shared.profileName
    }

    func refreshExtensionButtons() {
        guard !isPopup else { return }
        toolbar.setExtensionButtons(ExtensionManager.shared.toolbarButtons(for: self))
        toolbar.needsLayout = true
    }

    private func updateDownloadButton() {
        let dm = DownloadManager.shared
        let show = !isPopup && !dm.sessionItems.isEmpty
        if toolbar.downloadButton.isHidden == show { toolbar.downloadButton.isHidden = !show; toolbar.needsLayout = true }
        toolbar.downloadButton.progress = dm.overallProgress
    }

    func downloadsUpdated(started: DownloadItem?) {
        updateDownloadButton()
        if let started, !started.isPrivate || isPrivate, window?.isKeyWindow == true {
            DispatchQueue.main.async { [weak self] in self?.showDownloadBubble(autoClose: true) }
        }
    }

    private func toggleDownloadBubble() {
        if let p = downloadPopover, p.isShown { p.close(); return }
        showDownloadBubble(autoClose: false)
    }

    private func showDownloadBubble(autoClose: Bool) {
        guard !toolbar.downloadButton.isHidden else { return }
        downloadPopover?.close()
        let vc = DownloadBubbleController()
        vc.browser = self
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = vc
        p.show(relativeTo: toolbar.downloadButton.bounds, of: toolbar.downloadButton, preferredEdge: .minY)
        downloadPopover = p
        if autoClose {
            scheduleTimer(5) { [weak p] in p?.close() }
        }
    }

    private func showMediaMenu() {
        let m = NSMenu()
        for c in Self.all {
            for t in c.tabs where t.isAudible || t.isMuted {
                let item = NSMenuItem(title: t.title, action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
                let target = BlockMenuTarget { [weak c, weak t] in
                    guard let c, let t else { return }
                    c.select(t); c.window?.makeKeyAndOrderFront(nil)
                }
                item.target = target; item.representedObject = target
                item.image = (t.favicon ?? Icon.defaultFavicon(color: .gray)).resized(16)
                let sub = NSMenu()
                let mute = NSMenuItem(title: t.isMuted ? "Unmute" : "Mute", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
                let mt = BlockMenuTarget { [weak t] in t?.setMuted(!(t?.isMuted ?? false)) }
                mute.target = mt; mute.representedObject = mt
                let pause = NSMenuItem(title: "Pause", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
                let pt = BlockMenuTarget { [weak t] in t?.webView.pauseAllMediaPlayback(completionHandler: nil) }
                pause.target = pt; pause.representedObject = pt
                let go = NSMenuItem(title: "Go to Tab", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
                go.target = target; go.representedObject = target
                sub.items = [go, pause, mute]
                item.submenu = sub
                m.addItem(item)
            }
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: toolbar.mediaButton.bounds.maxY + 4), in: toolbar.mediaButton)
    }

    private func updateMediaButton() {
        let playing = Self.all.contains { $0.tabs.contains { $0.isAudible } }
        for c in Self.all where !c.isPopup {
            if c.toolbar.mediaButton.isHidden == playing {
                c.toolbar.mediaButton.isHidden = !playing
                c.toolbar.needsLayout = true
            }
        }
    }

    // MARK: Tabs

    @discardableResult
    func newTab(url: URL?, activate: Bool, index: Int? = nil, opener: Tab? = nil) -> Tab {
        let tab = makeTab(for: url)
        tab.opener = opener
        if url == nil { tab.ntpURL = Settings.shared.newTabURL }
        add(tab, at: index ?? tabs.count, activate: activate)
        tab.load(url ?? Settings.shared.newTabURL)
        return tab
    }

    /// Adds a tab that is not yet loaded (session restore).
    @discardableResult
    func addRestoredTab(url: URL, title: String, state: Data?, pinned: Bool, activate: Bool) -> Tab {
        let tab = Tab(profile: profile)
        tab.pendingRestore = PendingRestore(url: url, title: title, interactionState: state)
        tab.isPinned = pinned
        tab.updateFavicon()
        add(tab, at: tabs.count, activate: activate)
        return tab
    }

    private func add(_ tab: Tab, at index: Int, activate: Bool) {
        tab.controller = self
        tab.webView.underPageBackgroundColor = palette.isDark ? NSColor(hex: 0x202124) : .white
        var i = min(max(0, index), tabs.count)
        // Unpinned tabs go after pinned ones.
        let pinnedCount = tabs.filter(\.isPinned).count
        if !tab.isPinned { i = max(i, pinnedCount) } else { i = min(i, pinnedCount) }
        tabs.insert(tab, at: i)
        ExtensionManager.shared.controller?.didOpenTab(tab)
        if activate || activeTab == nil { select(tab) }
        tabStrip.relayout(animated: true)
        SessionStore.shared.changed()
    }

    func insertTab(_ tab: Tab, after: Tab?, activate: Bool) {
        var idx = tabs.count
        if let after, let i = tabs.firstIndex(where: { $0 === after }) {
            idx = i + 1
            // Chrome opens consecutive child tabs after previous children of the same opener.
            while idx < tabs.count, tabs[idx].opener === after { idx += 1 }
        }
        add(tab, at: idx, activate: activate)
    }

    func select(_ tab: Tab) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        let previous = activeTab
        if previous === tab { return }
        if findVisible { findBar.clear(on: previous) }
        if let previous, toolbar.omnibox.isEditing {
            previous.omniboxEditText = toolbar.omnibox.field.stringValue
            toolbar.omnibox.endEditing(revert: false)
        }
        previous?.webView.removeFromSuperview()
        activeTab = tab
        content.addSubview(tab.webView, positioned: .below, relativeTo: nil)
        tab.webView.frame = content.bounds
        tab.didBecomeActive()
        layoutContent()
        statusBubble.text = ""
        updateForActiveTab()
        tabStrip.relayout(animated: false)
        window?.title = tab.title
        ExtensionManager.shared.controller?.didActivateTab(tab, previousActiveTab: previous)
        ExtensionManager.shared.controller?.didSelectTabs([tab])
        refreshExtensionButtons()
        if findVisible, !findBar.field.stringValue.isEmpty { findBar.search(findBar.field.stringValue) }
        // Focus: the omnibox for the New Tab page, otherwise the page.
        if tab.isNewTabPage && tab.url?.isInternal != true && !isPopup {
            toolbar.omnibox.focus(selectAll: true)
        } else if tab.omniboxEditText != nil {
            toolbar.omnibox.focus(selectAll: false)
        } else if window?.firstResponder === toolbar.omnibox.field.currentEditor() || window?.firstResponder is NSTextView {
            window?.makeFirstResponder(tab.webView)
        }
        SessionStore.shared.changed()
    }

    private func updateForActiveTab() {
        toolbar.update(for: activeTab)
        popupTitle.needsDisplay = true
    }

    func closeTab(_ tab: Tab) {
        guard let idx = tabs.firstIndex(where: { $0 === tab }) else { return }
        if !isPrivate, let u = tab.url, !tab.isNewTabPage || tab.webView.backForwardList.backItem != nil {
            SessionStore.shared.recordClosedTab(url: u, title: tab.title, state: tab.webView.interactionState as? Data, index: idx)
        }
        let wasActive = tab === activeTab
        tabs.remove(at: idx)
        ExtensionManager.shared.controller?.didCloseTab(tab, windowIsClosing: windowClosing)
        if wasActive {
            activeTab = nil
            if !tabs.isEmpty {
                // Chrome: go to the opener if it's adjacent, otherwise the tab to the right.
                let next: Tab
                if let opener = tab.opener, tabs.contains(where: { $0 === opener }), tab.lastActivated > opener.lastActivated.addingTimeInterval(-0.5) {
                    next = opener
                } else {
                    next = tabs[min(idx, tabs.count - 1)]
                }
                select(next)
            }
        }
        tab.tearDown()
        if tabs.isEmpty && !windowClosing {
            window?.close()
            return
        }
        tabStrip.relayout(animated: true)
        updateMediaButton()
        SessionStore.shared.changed()
    }

    func moveTab(from: Int, to: Int) {
        guard from >= 0, from < tabs.count else { return }
        let t = tabs.remove(at: from)
        let dest = min(max(0, to), tabs.count)
        tabs.insert(t, at: dest)
        if from != dest { ExtensionManager.shared.controller?.didMoveTab(t, from: from, in: self) }
        tabStrip.relayout(animated: true)
        SessionStore.shared.changed()
    }

    func setPinned(_ tab: Tab, _ pinned: Bool) {
        guard let idx = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: idx)
        tab.isPinned = pinned
        let pinnedCount = tabs.filter(\.isPinned).count
        tabs.insert(tab, at: pinned ? pinnedCount : pinnedCount)
        tabStrip.relayout(animated: true)
        SessionStore.shared.changed()
    }

    @discardableResult
    func duplicate(_ tab: Tab, activate: Bool = true) -> Tab {
        let t = Tab(profile: profile)
        if let idx = tabs.firstIndex(where: { $0 === tab }) { add(t, at: idx + 1, activate: activate) } else { add(t, at: tabs.count, activate: activate) }
        if let state = tab.webView.interactionState {
            t.webView.interactionState = state
        } else if let u = tab.url {
            t.load(u)
        }
        return t
    }

    /// Removes a tab without tearing it down (for moving it to another window).
    func removeTabForTransfer(_ tab: Tab) {
        guard let idx = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: idx)
        ExtensionManager.shared.controller?.didCloseTab(tab, windowIsClosing: false)
        tab.webView.removeFromSuperview()
        if tab === activeTab {
            activeTab = nil
            if !tabs.isEmpty { select(tabs[min(idx, tabs.count - 1)]) }
        }
        tabStrip.relayout(animated: true)
        SessionStore.shared.changed()
    }

    func insertTransferred(_ tab: Tab, at index: Int) {
        add(tab, at: index, activate: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func detachTab(_ tab: Tab, toScreenPoint p: NSPoint, grab: NSPoint) -> BrowserWindowController? {
        guard tabs.count > 1, let w = window else { return nil }
        removeTabForTransfer(tab)
        var f = w.frame
        f.origin = NSPoint(x: p.x - grab.x, y: p.y - f.height + grab.y)
        let c = BrowserWindowController(isPrivate: isPrivate, isPopup: false, frame: f)
        c.add(tab, at: 0, activate: true)
        c.showWindow(nil)
        return c
    }

    func openTabInNewWindow(_ tab: Tab) {
        let c = BrowserWindowController(isPrivate: isPrivate, isPopup: false, frame: nil)
        c.add(tab, at: 0, activate: true)
        c.showWindow(nil)
    }

    func openPopup(_ tab: Tab, features: WKWindowFeatures) {
        var frame = Self.defaultFrame()
        if let w = features.width?.doubleValue { frame.size.width = max(250, w) }
        if let h = features.height?.doubleValue { frame.size.height = max(150, h + 28 + Metrics.toolbarHeight) }
        if let screen = window?.screen?.frame ?? NSScreen.main?.frame {
            if let x = features.x?.doubleValue { frame.origin.x = screen.minX + x } else { frame.origin.x = (window?.frame.midX ?? screen.midX) - frame.width / 2 }
            if let y = features.y?.doubleValue { frame.origin.y = screen.maxY - y - frame.height } else { frame.origin.y = (window?.frame.midY ?? screen.midY) - frame.height / 2 }
        }
        let c = BrowserWindowController(isPrivate: isPrivate, isPopup: true, frame: frame)
        c.add(tab, at: 0, activate: true)
        c.showWindow(nil)
    }

    // MARK: Tab events

    func tabChanged(_ tab: Tab, _ change: TabChange) {
        tabStrip.tabUpdated(tab, change)
        if change.contains(.audio) { updateMediaButton() }
        guard tab === activeTab else { return }
        if change.contains(.title) {
            window?.title = tab.title
            popupTitle.needsDisplay = true
        }
        if !change.intersection([.url, .loading, .navigation, .zoom, .favicon]).isEmpty {
            updateForActiveTab()
        }
        if change.contains(.url) || change.contains(.title) { SessionStore.shared.changed() }
    }

    func hoveredLinkChanged(_ tab: Tab) {
        guard tab === activeTab else { return }
        let href = tab.hoveredLink
        if href.isEmpty { statusBubble.text = ""; return }
        var display = href
        if let u = URL(string: href) { display = u.isWebURL ? (u.absoluteString.removingPercentEncoding ?? u.absoluteString) : href }
        statusBubble.text = display
        layoutContent()
        statusBubble.needsLayout = true
        statusBubble.needsDisplay = true
    }

    func tabStartedNavigation(_ tab: Tab) {
        if tab === activeTab, findVisible { hideFindBar() }
    }

    func tabCommitted(_ tab: Tab) {
        if tab === activeTab { updateForActiveTab() }
    }

    // MARK: Opening URLs

    /// Extension pages (webkit-extension://) must use their extension context's configuration.
    func makeTab(for url: URL?) -> Tab {
        if let url, url.scheme == "webkit-extension", let ctx = ExtensionManager.shared.controller?.extensionContext(for: url),
           let config = ctx.webViewConfiguration {
            config.applicationNameForUserAgent = UserAgent.applicationName
            let wv = BrowserWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), configuration: config)
            return Tab(webView: wv, isPrivate: isPrivate)
        }
        return Tab(profile: profile)
    }

    func openInNewTab(_ url: URL, from tab: Tab?, foreground: Bool) {
        let t = makeTab(for: url)
        t.opener = tab
        insertTab(t, after: tab ?? activeTab, activate: foreground)
        t.load(url)
    }

    func openInNewWindow(_ url: URL, isPrivate: Bool) {
        Self.newWindow(isPrivate: isPrivate, urls: [url])
    }

    /// Opens a URL honoring click modifiers (⌘ = background tab, ⌘⇧ = foreground tab, ⇧ = window).
    func open(_ url: URL, modifiers: NSEvent.ModifierFlags) {
        let m = modifiers.deviceIndependent
        if m.contains(.command) { openInNewTab(url, from: activeTab, foreground: m.contains(.shift)) }
        else if m.contains(.shift) { openInNewWindow(url, isPrivate: isPrivate) }
        else if let t = activeTab { t.load(url) }
        else { newTab(url: url, activate: true) }
    }

    /// Switches to an existing tab showing `url` (internal pages), or opens it.
    func openSingleton(_ url: URL) {
        for c in Self.all where c.isPrivate == isPrivate {
            if let t = c.tabs.first(where: { $0.url?.host == url.host && $0.url?.scheme == url.scheme }) {
                c.select(t)
                c.window?.makeKeyAndOrderFront(nil)
                if t.url != url { t.load(url) }
                return
            }
        }
        if let t = activeTab, t.isNewTabPage { t.load(url); return }
        newTab(url: url, activate: true)
    }

    func navigate(to url: URL, typed: Bool, httpFallback: Bool, modifiers: NSEvent.ModifierFlags) {
        let m = modifiers.deviceIndependent
        if m.contains(.command) || m.contains(.option) {
            let t = Tab(profile: profile)
            insertTab(t, after: activeTab, activate: m.contains(.option) || m.contains(.shift))
            t.load(url, typed: typed, httpFallback: httpFallback)
            return
        }
        if m.contains(.shift) { openInNewWindow(url, isPrivate: isPrivate); return }
        guard let t = activeTab else { newTab(url: url, activate: true); return }
        if url.scheme == "webkit-extension" && t.url?.scheme != "webkit-extension" {
            // Needs a web view built from the extension's configuration.
            let nt = newTab(url: url, activate: true, index: (tabs.firstIndex { $0 === t } ?? tabs.count) + 1)
            if t.isNewTabPage { closeTab(t) }
            window?.makeFirstResponder(nt.webView)
            return
        }
        t.load(url, typed: typed, httpFallback: httpFallback)
        window?.makeFirstResponder(t.webView)
        toolbar.update(for: t)
    }

    func openExternal(_ url: URL, from tab: Tab?, userInitiated: Bool) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return }
        let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        let origin = tab?.url?.host ?? ""
        if url.scheme == "mailto" || url.scheme == "tel" || url.scheme == "facetime" {
            NSWorkspace.shared.open(url)
            return
        }
        Dialogs.openExternal(appName: name, origin: origin, window: window) { ok in
            if ok { NSWorkspace.shared.open(url) }
        }
    }

    func focusWebContent() {
        guard let t = activeTab else { return }
        toolbar.omnibox.endEditing(revert: true)
        window?.makeFirstResponder(t.webView)
    }

    // MARK: Navigation actions

    private func navigateHistory(back: Bool, event: NSEvent) {
        guard let t = activeTab else { return }
        let item = back ? t.webView.backForwardList.backItem : t.webView.backForwardList.forwardItem
        if (event.buttonNumber == 2 || event.modifierFlags.contains(.command)), let item {
            openInNewTab(item.url, from: t, foreground: event.modifierFlags.contains(.shift))
            return
        }
        back ? t.webView.goBack() : t.webView.goForward()
    }

    private func historyMenu(back: Bool) -> NSMenu? {
        guard let t = activeTab else { return nil }
        let list = back ? Array(t.webView.backForwardList.backList.reversed()) : t.webView.backForwardList.forwardList
        guard !list.isEmpty else { return nil }
        let m = NSMenu()
        for item in list.prefix(15) {
            let mi = NSMenuItem(title: item.title?.nonEmpty ?? item.url.chromeDisplayString(), action: #selector(goToHistoryItem(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = item
            mi.image = (FaviconStore.shared.image(for: item.url) ?? Icon.defaultFavicon(color: .gray)).resized(16)
            m.addItem(mi)
        }
        m.addItem(.separator())
        let all = NSMenuItem(title: "Show Full History", action: #selector(showHistory(_:)), keyEquivalent: "")
        all.target = self
        all.image = Icon.template(Icon.history)
        m.addItem(all)
        return m
    }

    @objc private func goToHistoryItem(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? WKBackForwardListItem else { return }
        activeTab?.webView.go(to: item)
    }

    @objc func goBack(_ sender: Any?) { activeTab?.webView.goBack() }
    @objc func goForward(_ sender: Any?) { activeTab?.webView.goForward() }
    @objc func reloadPage(_ sender: Any?) { activeTab?.reload() }
    @objc func forceReload(_ sender: Any?) { activeTab?.reload(fromOrigin: true) }
    @objc func emptyCacheAndReload(_ sender: Any?) {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache]
        profile.dataStore.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in self?.activeTab?.reload(fromOrigin: true) }
    }
    @objc func stopLoading(_ sender: Any?) { activeTab?.webView.stopLoading() }

    @objc func goHome(_ sender: Any?) {
        let s = Settings.shared.homeURL
        activeTab?.load(URLFixer.fix(s) ?? Settings.shared.newTabURL)
    }

    @objc func openLocation(_ sender: Any?) {
        window?.makeKeyAndOrderFront(nil)
        toolbar.omnibox.focus(selectAll: true)
    }

    @objc func newTab(_ sender: Any?) {
        newTab(url: nil, activate: true)
        toolbar.omnibox.focus(selectAll: true)
    }

    @objc func newWindow(_ sender: Any?) { Self.newWindow(isPrivate: false, urls: []) }
    @objc func newIncognitoWindow(_ sender: Any?) { Self.newWindow(isPrivate: true, urls: []) }

    @objc func closeCurrentTab(_ sender: Any?) {
        if let sheet = window?.attachedSheet { window?.endSheet(sheet); return }
        guard let t = activeTab else { window?.performClose(nil); return }
        closeTab(t)
    }

    @objc func reopenClosedTab(_ sender: Any?) {
        if isPrivate { return }
        SessionStore.shared.reopenLast(in: self)
    }

    func reopen(url: URL, title: String, state: Data?, index: Int) {
        let t = Tab(profile: profile)
        add(t, at: index, activate: true)
        if let state {
            t.webView.interactionState = state
            if t.webView.url == nil { t.load(url) }
        } else {
            t.load(url)
        }
    }

    @objc func selectNextTab(_ sender: Any?) { cycleTab(1) }
    @objc func selectPreviousTab(_ sender: Any?) { cycleTab(-1) }

    private func cycleTab(_ d: Int) {
        guard let a = activeTab, let i = tabs.firstIndex(where: { $0 === a }), tabs.count > 1 else { return }
        select(tabs[(i + d + tabs.count) % tabs.count])
    }

    func selectTab(number n: Int) {
        guard !tabs.isEmpty else { return }
        if n == 9 { select(tabs[tabs.count - 1]) } else if n - 1 < tabs.count { select(tabs[n - 1]) }
    }

    @objc func duplicateTab(_ sender: Any?) { if let t = activeTab { duplicate(t) } }
    @objc func togglePinTab(_ sender: Any?) { if let t = activeTab { setPinned(t, !t.isPinned) } }
    @objc func toggleMuteTab(_ sender: Any?) { if let t = activeTab { t.setMuted(!t.isMuted) } }
    @objc func moveTabToNewWindow(_ sender: Any?) {
        guard let t = activeTab, tabs.count > 1 else { return }
        removeTabForTransfer(t)
        openTabInNewWindow(t)
    }

    // MARK: Zoom

    private static let zoomLevels: [Double] = [0.25, 0.33, 0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5]

    @objc func zoomIn(_ sender: Any?) {
        guard let t = activeTab else { return }
        t.setZoom(Self.zoomLevels.first { $0 > t.zoom + 0.001 } ?? 5)
    }

    @objc func zoomOut(_ sender: Any?) {
        guard let t = activeTab else { return }
        t.setZoom(Self.zoomLevels.last { $0 < t.zoom - 0.001 } ?? 0.25)
    }

    @objc func actualSize(_ sender: Any?) { activeTab?.setZoom(Settings.shared.defaultZoom) }

    func showZoomPopover(anchor: NSView, rect: CGRect) {
        guard let t = activeTab else { return }
        let vc = ZoomBubbleController(tab: t, browser: self)
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = vc
        p.show(relativeTo: rect, of: anchor, preferredEdge: .minY)
    }

    // MARK: Find

    @objc func showFind(_ sender: Any?) {
        guard activeTab != nil else { return }
        findVisible = true
        findBar.isHidden = false
        layoutContent()
        findBar.needsLayout = true
        findBar.activate(prefill: nil)
    }

    @objc func findNext(_ sender: Any?) {
        if !findVisible { showFind(nil) } else { findBar.step(forward: true) }
    }

    @objc func findPrevious(_ sender: Any?) {
        if !findVisible { showFind(nil) } else { findBar.step(forward: false) }
    }

    @objc func useSelectionForFind(_ sender: Any?) {
        activeTab?.webView.evaluateJavaScript("window.getSelection().toString()") { [weak self] r, _ in
            guard let self, let s = r as? String, !s.isEmpty else { return }
            self.findVisible = true
            self.findBar.isHidden = false
            self.layoutContent()
            self.findBar.activate(prefill: s)
        }
    }

    func hideFindBar() {
        guard findVisible else { return }
        findVisible = false
        findBar.isHidden = true
        findBar.finish(on: activeTab)
        if let t = activeTab { window?.makeFirstResponder(t.webView) }
    }

    // MARK: Bookmarks

    func bookmarkCurrentPage(anchor: NSView, rect: CGRect) {
        guard let t = activeTab, let url = t.url else { return }
        let store = BookmarkStore.shared
        let node = store.bookmark(for: url) ?? store.add(title: t.title, url: url.absoluteString)
        let vc = BookmarkBubbleController(node: node, isNew: store.bookmark(for: url) === node)
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = vc
        vc.popover = p
        p.show(relativeTo: rect, of: anchor, preferredEdge: .minY)
        toolbar.omnibox.needsDisplay = true
    }

    @objc func bookmarkThisTab(_ sender: Any?) {
        let o = toolbar.omnibox
        bookmarkCurrentPage(anchor: o, rect: CGRect(x: o.bounds.width - 33, y: 3, width: 28, height: 28))
    }

    @objc func bookmarkAllTabs(_ sender: Any?) {
        let a = NSAlert()
        a.messageText = "Bookmark all tabs"
        let name = NSTextField(string: "Saved tabs \(DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .none))")
        name.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        a.accessoryView = name
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window!) { [weak self] r in
            guard let self, r == .alertFirstButtonReturn else { return }
            let store = BookmarkStore.shared
            let folder = store.add(title: name.stringValue, url: nil)
            for t in self.tabs { if let u = t.url { store.add(title: t.title, url: u.absoluteString, to: folder) } }
        }
    }

    @objc func showBookmarkManager(_ sender: Any?) { openSingleton(InternalScheme.url("bookmarks")) }

    @objc func toggleBookmarksBar(_ sender: Any?) { Settings.shared.showBookmarksBar.toggle() }

    // MARK: Pages

    @objc func showHistory(_ sender: Any?) { openSingleton(InternalScheme.url("history")) }
    @objc func showDownloads(_ sender: Any?) { openSingleton(InternalScheme.url("downloads")) }
    @objc func showExtensions(_ sender: Any?) { openSingleton(InternalScheme.url("extensions")) }
    @objc func showSettings(_ sender: Any?) { openSingleton(InternalScheme.url("settings")) }
    @objc func showClearBrowsingData(_ sender: Any?) {
        openSingleton(URL(string: "\(InternalScheme.name)://settings#clear")!)
    }

    func showPageInfo(anchor: NSView, rect: CGRect) {
        guard let t = activeTab else { return }
        let vc = PageInfoBubbleController(tab: t)
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = vc
        p.show(relativeTo: rect, of: anchor, preferredEdge: .minY)
    }

    @objc func showTabSearch(_ sender: Any?) {
        let vc = TabSearchController(browser: self)
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = vc
        vc.popover = p
        if isPopup { return }
        p.show(relativeTo: tabStrip.tabSearchRect, of: tabStrip, preferredEdge: .maxY)
    }

    // MARK: Page actions

    @objc func printPage(_ sender: Any?) {
        guard let t = activeTab, let w = window else { return }
        let info = NSPrintInfo.shared
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = false
        let op = t.webView.printOperation(with: info)
        op.view?.frame = t.webView.bounds
        op.runModal(for: w, delegate: nil, didRun: nil, contextInfo: nil)
    }

    @objc func savePageAs(_ sender: Any?) {
        guard let t = activeTab, let w = window else { return }
        let panel = NSSavePanel()
        let base = DownloadManager.sanitize(t.title)
        panel.nameFieldStringValue = base + ".webarchive"
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 26), pullsDown: false)
        popup.addItems(withTitles: ["Web Archive", "PDF"])
        let target = BlockMenuTarget { [weak panel, weak popup] in
            guard let panel, let popup else { return }
            let ext = popup.indexOfSelectedItem == 0 ? "webarchive" : "pdf"
            panel.nameFieldStringValue = ((panel.nameFieldStringValue as NSString).deletingPathExtension as String) + "." + ext
        }
        popup.target = target
        popup.action = #selector(BlockMenuTarget.run(_:))
        let acc = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 40))
        let label = NSTextField(labelWithString: "Format:")
        label.frame = NSRect(x: 20, y: 10, width: 60, height: 20)
        popup.frame.origin = NSPoint(x: 80, y: 7)
        acc.addSubview(label)
        acc.addSubview(popup)
        panel.accessoryView = acc
        panel.beginSheetModal(for: w) { r in
            _ = target
            guard r == .OK, let url = panel.url else { return }
            if popup.indexOfSelectedItem == 1 {
                t.webView.createPDF { result in if case .success(let d) = result { try? d.write(to: url) } }
            } else {
                t.webView.createWebArchiveData { result in if case .success(let d) = result { try? d.write(to: url) } }
            }
        }
    }

    @objc func viewSource(_ sender: Any?) {
        guard let t = activeTab, let url = t.webView.url, url.isWebURL || url.scheme == "file" else { return }
        let store = profile.dataStore
        store.httpCookieStore.getAllCookies { [weak self] cookies in
            var req = URLRequest(url: url)
            let relevant = cookies.filter { c in
                guard let host = url.host else { return false }
                let d = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
                return host == d || host.hasSuffix("." + d)
            }
            for (k, v) in HTTPCookie.requestHeaderFields(with: relevant) { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(UserAgent.applicationName)", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: req) { data, _, _ in
                let text = data.flatMap { String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .isoLatin1) } ?? ""
                DispatchQueue.main.async {
                    guard let self else { return }
                    let src = InternalSchemeHandler.shared.registerViewSource(url: url, text: text)
                    self.openInNewTab(src, from: t, foreground: true)
                }
            }.resume()
        }
    }

    @objc func showDevTools(_ sender: Any?) { inspector(console: false) }
    @objc func showJSConsole(_ sender: Any?) { inspector(console: true) }

    private func inspector(console: Bool) {
        guard let wv = activeTab?.webView else { return }
        // WebKit's Web Inspector (private but long-stable entry point; guarded).
        let key = "_inspector"
        guard wv.responds(to: NSSelectorFromString(key)), let insp = wv.value(forKey: key) as? NSObject else { return }
        let sel = NSSelectorFromString(console ? "showConsole" : "show")
        if insp.responds(to: sel) { insp.perform(sel) }
    }

    @objc func openFile(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window!) { [weak self] r in
            guard r == .OK, let self else { return }
            for (i, u) in panel.urls.enumerated() {
                if i == 0, let t = self.activeTab, t.isNewTabPage { t.load(u) } else { self.newTab(url: u, activate: i == 0) }
            }
        }
    }

    @objc func copyURL(_ sender: Any?) {
        guard let u = activeTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(u.absoluteString, forType: .string)
    }

    // MARK: Menus

    func contextMenuItems(for tab: Tab) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        func add(_ title: String, _ block: @escaping () -> Void) {
            let target = BlockMenuTarget(block)
            let i = NSMenuItem(title: title, action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
            i.target = target
            i.representedObject = target
            items.append(i)
        }
        add("New Tab to the Right") { [weak self, weak tab] in
            guard let self else { return }
            let idx = (tab.flatMap { t in self.tabs.firstIndex { $0 === t } } ?? self.tabs.count - 1) + 1
            self.newTab(url: nil, activate: true, index: idx)
            self.toolbar.omnibox.focus(selectAll: true)
        }
        items.append(.separator())
        add("Reload") { [weak tab] in tab?.reload() }
        add("Duplicate") { [weak self, weak tab] in if let tab { self?.duplicate(tab) } }
        add(tab.isPinned ? "Unpin" : "Pin") { [weak self, weak tab] in if let tab { self?.setPinned(tab, !tab.isPinned) } }
        add(tab.isMuted ? "Unmute Site" : "Mute Site") { [weak tab] in tab?.setMuted(!(tab?.isMuted ?? false)) }
        items.append(.separator())
        if tabs.count > 1 {
            add("Move Tab to New Window") { [weak self, weak tab] in
                guard let self, let tab else { return }
                self.removeTabForTransfer(tab)
                self.openTabInNewWindow(tab)
            }
            items.append(.separator())
        }
        add("Close") { [weak self, weak tab] in if let tab { self?.closeTab(tab) } }
        add("Close Other Tabs") { [weak self, weak tab] in
            guard let self else { return }
            for t in self.tabs where t !== tab && !t.isPinned { self.closeTab(t) }
        }
        add("Close Tabs to the Right") { [weak self, weak tab] in
            guard let self, let tab, let i = self.tabs.firstIndex(where: { $0 === tab }) else { return }
            for t in self.tabs.suffix(from: i + 1) { self.closeTab(t) }
        }
        return items
    }

    private func showAppMenu() {
        let m = AppMenuBuilder.menu(for: self)
        m.popUp(positioning: nil, at: NSPoint(x: toolbar.menuButton.bounds.maxX - 280, y: toolbar.menuButton.bounds.maxY + 4), in: toolbar.menuButton)
    }

    private func showProfileMenu() {
        let m = NSMenu()
        let name = NSMenuItem(title: isPrivate ? "Incognito" : Settings.shared.profileName, action: nil, keyEquivalent: "")
        name.isEnabled = false
        name.image = Avatar.image(diameter: 28, isPrivate: isPrivate, palette: palette)
        m.addItem(name)
        m.addItem(.separator())
        if isPrivate {
            let close = NSMenuItem(title: "Close Incognito", action: #selector(closeIncognito(_:)), keyEquivalent: "")
            close.target = self
            m.addItem(close)
        } else {
            let edit = NSMenuItem(title: "Customize Profile…", action: #selector(showSettings(_:)), keyEquivalent: "")
            edit.target = self
            m.addItem(edit)
            let inc = NSMenuItem(title: "Open Incognito Window", action: #selector(newIncognitoWindow(_:)), keyEquivalent: "")
            inc.target = self
            m.addItem(inc)
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: toolbar.avatarButton.bounds.maxY + 4), in: toolbar.avatarButton)
    }

    @objc func closeIncognito(_ sender: Any?) {
        for c in Self.all where c.isPrivate { c.window?.close() }
    }

    // MARK: Keyboard shortcuts not covered by the menu bar

    func handleShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let m = event.modifierFlags.deviceIndependent.subtracting([.numericPad, .function, .capsLock])
        let chars = event.charactersIgnoringModifiers ?? ""
        if m == .command, let n = Int(chars), (1...9).contains(n) { selectTab(number: n); return true }
        if m == [.command, .option] {
            if event.keyCode == 124 { selectNextTab(nil); return true }   // →
            if event.keyCode == 123 { selectPreviousTab(nil); return true } // ←
        }
        if m == .control && event.keyCode == 48 { selectNextTab(nil); return true }               // ⌃⇥
        if m == [.control, .shift] && event.keyCode == 48 { selectPreviousTab(nil); return true }  // ⌃⇧⇥
        if m == .control, event.keyCode == 121 { selectNextTab(nil); return true }   // ⌃PgDn
        if m == .control, event.keyCode == 116 { selectPreviousTab(nil); return true } // ⌃PgUp
        if m == [.command, .shift] && (chars == "}" || chars == "]") { selectNextTab(nil); return true }
        if m == [.command, .shift] && (chars == "{" || chars == "[") { selectPreviousTab(nil); return true }
        if m == .command && event.keyCode == 53 { activeTab?.webView.stopLoading(); return true } // ⌘. handled by menu; ⌘Esc
        if m.isEmpty && event.keyCode == 53 {
            if findVisible { hideFindBar(); return true }
            if let t = activeTab, t.isLoading, window?.firstResponder === t.webView { t.webView.stopLoading(); return false }
        }
        if m == .command && (chars == "+" || chars == "=") { zoomIn(nil); return true }
        if m == [.command, .shift] && chars == "+" { zoomIn(nil); return true }
        return false
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let t = activeTab
        switch item.action {
        case #selector(goBack(_:)): return t?.webView.canGoBack ?? false
        case #selector(goForward(_:)): return t?.webView.canGoForward ?? false
        case #selector(toggleBookmarksBar(_:)): item.state = Settings.shared.showBookmarksBar ? .on : .off; return !isPopup
        case #selector(togglePinTab(_:)): item.title = (t?.isPinned ?? false) ? "Unpin Tab" : "Pin Tab"; return t != nil
        case #selector(toggleMuteTab(_:)): item.title = (t?.isMuted ?? false) ? "Unmute Site" : "Mute Site"; return t != nil
        case #selector(moveTabToNewWindow(_:)): return tabs.count > 1
        case #selector(reopenClosedTab(_:)): return !isPrivate && SessionStore.shared.canReopen
        case #selector(viewSource(_:)): return t?.webView.url?.isWebURL ?? false
        case #selector(actualSize(_:)): return abs((t?.zoom ?? 1) - Settings.shared.defaultZoom) > 0.001
        default: return true
        }
    }

    // MARK: NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        if let i = Self.all.firstIndex(where: { $0 === self }) { Self.all.remove(at: i); Self.all.insert(self, at: 0) }
        ExtensionManager.shared.controller?.didFocusWindow(self)
        root.needsDisplay = true
        tabStrip.needsDisplay = true
        (window as? BrowserWindow)?.layoutTrafficLights()
        AppDelegate.shared?.rebuildDynamicMenus()
    }

    func windowDidResignKey(_ notification: Notification) {
        root.needsDisplay = true
        tabStrip.needsDisplay = true
        toolbar.omnibox.closePopup()
    }

    func windowDidBecomeMain(_ notification: Notification) { mainStateChanged() }
    func windowDidResignMain(_ notification: Notification) { mainStateChanged() }

    private func mainStateChanged() {
        root.needsDisplay = true
        tabStrip.needsDisplay = true
        toolbar.refreshAll()
        bookmarksBar.subviews.forEach { $0.needsDisplay = true }
    }

    func windowDidResize(_ notification: Notification) {
        (window as? BrowserWindow)?.layoutTrafficLights()
        toolbar.omnibox.closePopup()
        SessionStore.shared.changed()
    }

    func windowDidMove(_ notification: Notification) { SessionStore.shared.changed() }

    func windowWillEnterFullScreen(_ notification: Notification) { root.needsLayout = true }
    func windowDidEnterFullScreen(_ notification: Notification) { root.needsLayout = true; layoutChrome() }
    func windowDidExitFullScreen(_ notification: Notification) {
        root.needsLayout = true
        layoutChrome()
        (window as? BrowserWindow)?.layoutTrafficLights()
    }

    func windowWillClose(_ notification: Notification) {
        windowClosing = true
        if !isPrivate && !isPopup && !tabs.isEmpty && !AppDelegate.isTerminating {
            SessionStore.shared.recordClosedWindow(self)
        }
        for t in tabs {
            ExtensionManager.shared.controller?.didCloseTab(t, windowIsClosing: true)
            t.tearDown()
        }
        tabs.removeAll()
        activeTab = nil
        ExtensionManager.shared.controller?.didCloseWindow(self)
        toolbar.omnibox.closePopup()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        Self.all.removeAll { $0 === self }
        if isPrivate { WebProfile.endIncognitoSessionIfUnused() }
        if !AppDelegate.isTerminating { SessionStore.shared.changed() }
        updateMediaButton()
    }
}
