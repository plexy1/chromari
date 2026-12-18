import WebKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static weak var shared: AppDelegate?
    static var isTerminating = false
    private var launched = false
    private var pendingURLs: [URL] = []
    private let historyMenu = NSMenu(title: "History")
    private let bookmarksMenu = NSMenu(title: "Bookmarks")
    private let profilesMenu = NSMenu(title: "Profiles")
    private var recentHistory: [HistoryURL] = []

    override init() {
        super.init()
        AppDelegate.shared = self
    }

    // MARK: Lifecycle

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        UserDefaults.standard.set(false, forKey: "NSFullScreenMenuItemEverywhere")
        buildMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ExtensionManager.shared.loadAll()
        _ = FaviconStore.shared
        // Pre-fetch the search engine's icon (shown in the omnibox).
        if let home = URL(string: Settings.shared.searchEngine.home) { FaviconStore.shared.ensureIcon(for: home) }

        var restored = false
        switch Settings.shared.startup {
        case "continue": restored = SessionStore.shared.restore()
        case "pages":
            let urls = Settings.shared.startupPages.compactMap { URLFixer.fix($0) }
            if !urls.isEmpty { BrowserWindowController.newWindow(isPrivate: false, urls: urls); restored = true }
        default: break
        }
        launched = true
        if !pendingURLs.isEmpty {
            openURLs(pendingURLs)
            pendingURLs = []
        } else if !restored {
            BrowserWindowController.newWindow(isPrivate: false, urls: [])
        }
        NSApp.activate()
        if !Settings.shared.firstRunDone {
            Settings.shared.firstRunDone = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.runFirstRun() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if BrowserWindowController.all.isEmpty { BrowserWindowController.newWindow(isPrivate: false, urls: []) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let active = DownloadManager.shared.active.count
        if active > 0 {
            let a = NSAlert()
            a.messageText = active == 1 ? "A download is in progress" : "\(active) downloads are in progress"
            a.informativeText = "If you quit now, the download\(active == 1 ? "" : "s") will be canceled."
            a.addButton(withTitle: "Quit")
            a.addButton(withTitle: "Cancel")
            if a.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        AppDelegate.isTerminating = true
        SessionStore.shared.flush()
        BookmarkStore.shared.flush()
        DownloadManager.shared.flush()
        return .terminateNow
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        m.addItem(withTitle: "New Window", action: #selector(newWindow(_:)), keyEquivalent: "").target = self
        m.addItem(withTitle: "New Incognito Window", action: #selector(newIncognitoWindow(_:)), keyEquivalent: "").target = self
        return m
    }

    // MARK: Opening URLs / files

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: s) else { return }
        if launched { openURLs([url]) } else { pendingURLs.append(url) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if launched { openURLs(urls) } else { pendingURLs.append(contentsOf: urls) }
    }

    private func openURLs(_ urls: [URL]) {
        let resolved: [URL] = urls.map { u in
            // .webloc / .url files
            if u.isFileURL, ["webloc", "url"].contains(u.pathExtension.lowercased()) {
                if let d = NSDictionary(contentsOf: u), let s = d["URL"] as? String, let target = URL(string: s) { return target }
                if let text = try? String(contentsOf: u, encoding: .utf8),
                   let line = text.split(separator: "\n").first(where: { $0.hasPrefix("URL=") }),
                   let target = URL(string: String(line.dropFirst(4)).trimmed) { return target }
            }
            return u
        }
        if let c = BrowserWindowController.all.first(where: { !$0.isPopup && !$0.isPrivate }) {
            for (i, u) in resolved.enumerated() {
                if i == 0, let t = c.activeTab, t.isNewTabPage, t.webView.backForwardList.backItem == nil { t.load(u) }
                else { c.newTab(url: u, activate: true) }
            }
            c.window?.makeKeyAndOrderFront(nil)
        } else {
            BrowserWindowController.newWindow(isPrivate: false, urls: resolved)
        }
        NSApp.activate()
    }

    // MARK: First run

    private func runFirstRun() {
        let a = NSAlert()
        a.messageText = "Welcome to Chromari"
        var text = "Chromari uses Safari’s WebKit engine with Chrome’s look and feel."
        let canImport = ChromeImporter.isChromeInstalled && BookmarkStore.shared.isEmpty
        if canImport { text += "\n\nImport your bookmarks and history from Google Chrome? macOS may ask you to allow access to Chrome’s data." }
        a.informativeText = text
        if canImport {
            a.addButton(withTitle: "Import from Chrome")
            a.addButton(withTitle: "Not Now")
        } else {
            a.addButton(withTitle: "OK")
        }
        let showDefault = !DefaultBrowser.isDefault
        let defaultBox = NSButton(checkboxWithTitle: "Make Chromari the default browser", target: nil, action: nil)
        defaultBox.state = .off
        if showDefault { a.accessoryView = defaultBox }
        let r = a.runModal()
        if showDefault && defaultBox.state == .on { DefaultBrowser.makeDefault() }
        if canImport && r == .alertFirstButtonReturn {
            ChromeImporter.run(window: nil, bookmarks: true, history: true) { summary in
                if let err = summary["error"] as? String {
                    Dialogs.info("Couldn’t import from Chrome", err)
                } else {
                    let b = summary["bookmarks"] as? Int ?? 0
                    let h = summary["history"] as? Int ?? 0
                    Dialogs.info("Import complete", "Imported \(b) bookmarks and \(h) history entries from Chrome.")
                }
            }
        }
    }

    // MARK: App-level actions (used when no browser window is open)

    @objc func newWindow(_ sender: Any?) { BrowserWindowController.newWindow(isPrivate: false, urls: []) }
    @objc func newIncognitoWindow(_ sender: Any?) { BrowserWindowController.newWindow(isPrivate: true, urls: []) }
    @objc func newTab(_ sender: Any?) {
        if let c = BrowserWindowController.current { c.newTab(sender) } else { newWindow(sender) }
    }
    @objc func openLocation(_ sender: Any?) {
        if BrowserWindowController.current == nil { newWindow(nil) }
        BrowserWindowController.current?.openLocation(nil)
    }
    @objc func showSettings(_ sender: Any?) {
        if BrowserWindowController.current == nil { newWindow(nil) }
        BrowserWindowController.current?.showSettings(nil)
    }
    @objc func showHistory(_ sender: Any?) {
        if BrowserWindowController.current == nil { newWindow(nil) }
        BrowserWindowController.current?.showHistory(nil)
    }
    @objc func showDownloads(_ sender: Any?) {
        if BrowserWindowController.current == nil { newWindow(nil) }
        BrowserWindowController.current?.showDownloads(nil)
    }
    @objc func showExtensions(_ sender: Any?) {
        if BrowserWindowController.current == nil { newWindow(nil) }
        BrowserWindowController.current?.showExtensions(nil)
    }
    @objc func showBookmarkManager(_ sender: Any?) {
        if BrowserWindowController.current == nil { newWindow(nil) }
        BrowserWindowController.current?.showBookmarkManager(nil)
    }
    @objc func reopenClosedTab(_ sender: Any?) {
        if let c = BrowserWindowController.current { c.reopenClosedTab(sender) }
        else { let c = BrowserWindowController.newWindow(isPrivate: false, urls: []); SessionStore.shared.reopenLast(in: c) }
    }
    @objc func toggleBookmarksBar(_ sender: Any?) { Settings.shared.showBookmarksBar.toggle() }
    @objc func makeDefaultBrowser(_ sender: Any?) { DefaultBrowser.makeDefault() }
    @objc func importFromChrome(_ sender: Any?) {
        ChromeImporter.run(window: NSApp.keyWindow, bookmarks: true, history: true) { summary in
            if let err = summary["error"] as? String { Dialogs.info("Couldn’t import from Chrome", err) }
            else { Dialogs.info("Import complete", "Imported \(summary["bookmarks"] as? Int ?? 0) bookmarks and \(summary["history"] as? Int ?? 0) history entries.") }
        }
    }
    @objc func showAbout(_ sender: Any?) {
        let credits = NSAttributedString(string: "A WebKit browser with Chrome’s design.\nWebKit \(Bundle(identifier: "com.apple.WebKit")?.infoDictionary?["CFBundleVersion"] as? String ?? "")\nIcons from the Chromium project (BSD license).",
                                         attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
    @objc func openHelp(_ sender: Any?) {
        if let u = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt") { NSWorkspace.shared.open(u) }
    }

    // MARK: Menu bar

    private func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        return i
    }

    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let m = NSMenu(title: title)
        items.forEach { m.addItem($0) }
        top.submenu = m
        return top
    }

    private func buildMainMenu() {
        let main = NSMenu()
        let appName = "Chromari"

        main.addItem(submenu(appName, [
            { let i = item("About \(appName)", #selector(showAbout(_:))); i.target = self; return i }(),
            .separator(),
            item("Settings…", #selector(AppDelegate.showSettings(_:)), ","),
            { let i = item("Make Chromari the Default Browser", #selector(makeDefaultBrowser(_:))); i.target = self; return i }(),
            { let i = item("Import Bookmarks and History from Chrome…", #selector(importFromChrome(_:))); i.target = self; return i }(),
            .separator(),
            { let i = item("Services", nil); i.submenu = NSMenu(); NSApp.servicesMenu = i.submenu; return i }(),
            .separator(),
            item("Hide \(appName)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit \(appName)", #selector(NSApplication.terminate(_:)), "q"),
        ]))

        main.addItem(submenu("File", [
            item("New Tab", #selector(AppDelegate.newTab(_:)), "t"),
            item("New Window", #selector(AppDelegate.newWindow(_:)), "n"),
            item("New Incognito Window", #selector(AppDelegate.newIncognitoWindow(_:)), "n", [.command, .shift]),
            item("Reopen Closed Tab", #selector(AppDelegate.reopenClosedTab(_:)), "t", [.command, .shift]),
            item("Open File…", #selector(BrowserWindowController.openFile(_:)), "o"),
            item("Open Location…", #selector(AppDelegate.openLocation(_:)), "l"),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]),
            item("Close Tab", #selector(BrowserWindowController.closeCurrentTab(_:)), "w"),
            item("Save Page As…", #selector(BrowserWindowController.savePageAs(_:)), "s"),
            .separator(),
            item("Copy URL", #selector(BrowserWindowController.copyURL(_:)), "c", [.command, .shift]),
            .separator(),
            item("Print…", #selector(BrowserWindowController.printPage(_:)), "p"),
        ]))

        main.addItem(submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift]),
            item("Delete", #selector(NSText.delete(_:))),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            submenu("Find", [
                item("Find…", #selector(BrowserWindowController.showFind(_:)), "f"),
                item("Find Next", #selector(BrowserWindowController.findNext(_:)), "g"),
                item("Find Previous", #selector(BrowserWindowController.findPrevious(_:)), "g", [.command, .shift]),
                item("Use Selection for Find", #selector(BrowserWindowController.useSelectionForFind(_:)), "e"),
            ]),
            submenu("Spelling and Grammar", [
                item("Show Spelling and Grammar", #selector(NSText.showGuessPanel(_:)), ":"),
                item("Check Document Now", #selector(NSText.checkSpelling(_:)), ";"),
                item("Check Spelling While Typing", #selector(NSTextView.toggleContinuousSpellChecking(_:))),
            ]),
            submenu("Substitutions", [
                item("Smart Quotes", #selector(NSTextView.toggleAutomaticQuoteSubstitution(_:))),
                item("Smart Dashes", #selector(NSTextView.toggleAutomaticDashSubstitution(_:))),
                item("Text Replacement", #selector(NSTextView.toggleAutomaticTextReplacement(_:))),
            ]),
            submenu("Speech", [
                item("Start Speaking", #selector(NSTextView.startSpeaking(_:))),
                item("Stop Speaking", #selector(NSTextView.stopSpeaking(_:))),
            ]),
        ]))

        let viewMenu = submenu("View", [
            item("Always Show Bookmarks Bar", #selector(AppDelegate.toggleBookmarksBar(_:)), "b", [.command, .shift]),
            .separator(),
            item("Stop", #selector(BrowserWindowController.stopLoading(_:)), "."),
            item("Reload This Page", #selector(BrowserWindowController.reloadPage(_:)), "r"),
            item("Force Reload This Page", #selector(BrowserWindowController.forceReload(_:)), "r", [.command, .shift]),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
            item("Actual Size", #selector(BrowserWindowController.actualSize(_:)), "0"),
            item("Zoom In", #selector(BrowserWindowController.zoomIn(_:)), "+"),
            item("Zoom Out", #selector(BrowserWindowController.zoomOut(_:)), "-"),
            .separator(),
            submenu("Developer", [
                item("View Source", #selector(BrowserWindowController.viewSource(_:)), "u", [.command, .option]),
                item("Developer Tools", #selector(BrowserWindowController.showDevTools(_:)), "i", [.command, .option]),
                item("JavaScript Console", #selector(BrowserWindowController.showJSConsole(_:)), "j", [.command, .option]),
            ]),
        ])
        main.addItem(viewMenu)

        let historyTop = NSMenuItem(title: "History", action: nil, keyEquivalent: "")
        historyMenu.delegate = self
        historyTop.submenu = historyMenu
        main.addItem(historyTop)

        let bookmarksTop = NSMenuItem(title: "Bookmarks", action: nil, keyEquivalent: "")
        bookmarksMenu.delegate = self
        bookmarksTop.submenu = bookmarksMenu
        main.addItem(bookmarksTop)

        let profilesTop = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        profilesMenu.delegate = self
        profilesTop.submenu = profilesMenu
        main.addItem(profilesTop)

        main.addItem(submenu("Tab", [
            item("Select Next Tab", #selector(BrowserWindowController.selectNextTab(_:)), "→", [.command, .option]),
            item("Select Previous Tab", #selector(BrowserWindowController.selectPreviousTab(_:)), "←", [.command, .option]),
            item("Search Tabs…", #selector(BrowserWindowController.showTabSearch(_:)), "a", [.command, .shift]),
            .separator(),
            item("Duplicate Tab", #selector(BrowserWindowController.duplicateTab(_:))),
            item("Pin Tab", #selector(BrowserWindowController.togglePinTab(_:))),
            item("Mute Site", #selector(BrowserWindowController.toggleMuteTab(_:))),
            .separator(),
            item("Move Tab to New Window", #selector(BrowserWindowController.moveTabToNewWindow(_:))),
        ]))

        let windowMenu = NSMenu(title: "Window")
        [item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
         item("Zoom", #selector(NSWindow.performZoom(_:))),
         .separator(),
         item("Downloads", #selector(AppDelegate.showDownloads(_:)), "j", [.command, .shift]),
         item("Extensions", #selector(AppDelegate.showExtensions(_:))),
         .separator(),
         item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))].forEach { windowMenu.addItem($0) }
        let windowTop = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        windowTop.submenu = windowMenu
        main.addItem(windowTop)
        NSApp.windowsMenu = windowMenu

        let helpMenu = NSMenu(title: "Help")
        let notices = item("Chromari Notices", #selector(openHelp(_:)))
        notices.target = self
        helpMenu.addItem(notices)
        let helpTop = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        helpTop.submenu = helpMenu
        main.addItem(helpTop)
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = main
        rebuildDynamicMenus()
    }

    func rebuildDynamicMenus() {
        HistoryStore.shared.recent(limit: 15) { [weak self] list in self?.recentHistory = list }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === historyMenu { fillHistory(menu) }
        else if menu === bookmarksMenu { fillBookmarks(menu) }
        else if menu === profilesMenu { fillProfiles(menu) }
    }

    private func fillHistory(_ m: NSMenu) {
        m.removeAllItems()
        m.addItem(item("Home", #selector(BrowserWindowController.goHome(_:)), "h", [.command, .shift]))
        m.addItem(item("Back", #selector(BrowserWindowController.goBack(_:)), "["))
        m.addItem(item("Forward", #selector(BrowserWindowController.goForward(_:)), "]"))
        m.addItem(.separator())
        let closedHeader = item("Recently Closed", nil)
        closedHeader.isEnabled = false
        m.addItem(closedHeader)
        for e in SessionStore.shared.closedTabs.prefix(10) {
            let i = NSMenuItem(title: e.title.isEmpty ? e.url.absoluteString : String(e.title.prefix(60)), action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
            let t = BlockMenuTarget {
                let c = BrowserWindowController.current ?? BrowserWindowController.newWindow(isPrivate: false, urls: [])
                SessionStore.shared.reopen(e, in: c)
            }
            i.target = t; i.representedObject = t
            i.image = (FaviconStore.shared.image(for: e.url) ?? Icon.defaultFavicon(color: .gray)).resized(16)
            m.addItem(i)
        }
        m.addItem(.separator())
        let visitedHeader = item("Recently Visited", nil)
        visitedHeader.isEnabled = false
        m.addItem(visitedHeader)
        for h in recentHistory.prefix(15) {
            guard let u = URL(string: h.url) else { continue }
            let i = NSMenuItem(title: String((h.title.isEmpty ? h.url : h.title).prefix(60)), action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
            let t = BlockMenuTarget {
                if let c = BrowserWindowController.current { c.open(u, modifiers: NSApp.currentEvent?.modifierFlags ?? []) }
                else { BrowserWindowController.newWindow(isPrivate: false, urls: [u]) }
            }
            i.target = t; i.representedObject = t
            i.image = (FaviconStore.shared.image(for: u) ?? Icon.defaultFavicon(color: .gray)).resized(16)
            m.addItem(i)
        }
        m.addItem(.separator())
        m.addItem(item("Show Full History", #selector(AppDelegate.showHistory(_:)), "y"))
        rebuildDynamicMenus()
    }

    private func fillBookmarks(_ m: NSMenu) {
        m.removeAllItems()
        m.addItem(item("Bookmark Manager", #selector(AppDelegate.showBookmarkManager(_:)), "b", [.command, .option]))
        m.addItem(item("Bookmark This Tab…", #selector(BrowserWindowController.bookmarkThisTab(_:)), "d"))
        m.addItem(item("Bookmark All Tabs…", #selector(BrowserWindowController.bookmarkAllTabs(_:)), "d", [.command, .shift]))
        m.addItem(.separator())
        let store = BookmarkStore.shared
        let bar = BrowserWindowController.current?.bookmarksBar ?? BookmarksBarView(frame: .zero)
        for n in store.bar.children ?? [] { m.addItem(bar.menuItem(for: n)) }
        if !(store.other.children ?? []).isEmpty {
            m.addItem(.separator())
            let other = NSMenuItem(title: "Other Bookmarks", action: nil, keyEquivalent: "")
            other.image = Icon.template(Icon.folder)
            let sub = NSMenu()
            for n in store.other.children ?? [] { sub.addItem(bar.menuItem(for: n)) }
            other.submenu = sub
            m.addItem(other)
        }
    }

    private func fillProfiles(_ m: NSMenu) {
        m.removeAllItems()
        let me = NSMenuItem(title: Settings.shared.profileName, action: nil, keyEquivalent: "")
        me.state = .on
        me.image = Avatar.image(diameter: 16, isPrivate: false, palette: .light)
        m.addItem(me)
        m.addItem(.separator())
        m.addItem(item("Edit Profile…", #selector(AppDelegate.showSettings(_:))))
        m.addItem(item("Open Incognito Window", #selector(AppDelegate.newIncognitoWindow(_:)), "n", [.command, .shift]))
    }
}
