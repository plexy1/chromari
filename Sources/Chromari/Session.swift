import WebKit

struct ClosedTabEntry {
    let url: URL
    let title: String
    let state: Data?
    let index: Int
    let closedAt: Date
}

/// Session restore ("Continue where you left off") and recently closed tabs/windows.
@MainActor
final class SessionStore {
    static let shared = SessionStore()

    struct TabState: Codable {
        var url: String
        var title: String
        var pinned: Bool
        var state: Data?
    }

    struct WindowState: Codable {
        var frame: [Double]
        var tabs: [TabState]
        var active: Int
        var fullscreen: Bool?
    }

    private let fileURL = AppPaths.file("Session.json")
    private let saver = Debouncer(delay: 1.5)
    private(set) var closedTabs: [ClosedTabEntry] = []
    private(set) var closedWindows: [WindowState] = []
    var suspended = false

    var canReopen: Bool { !closedTabs.isEmpty || !closedWindows.isEmpty }

    func changed() {
        guard !suspended else { return }
        saver.call { [weak self] in self?.save() }
    }

    func flush() { saver.cancel(); save() }

    private func snapshot(of c: BrowserWindowController) -> WindowState? {
        guard !c.isPrivate, !c.isPopup, let w = c.window, !c.tabs.isEmpty else { return nil }
        let f = w.frame
        var tabs: [TabState] = []
        for t in c.tabs {
            guard let u = t.url, u.scheme != "about" || u.absoluteString != "about:blank" else { continue }
            let state = (t.webView.interactionState as? Data) ?? t.pendingRestore?.interactionState
            // Large histories can make the file big; keep state only below 512 KB per tab.
            tabs.append(TabState(url: u.absoluteString, title: t.title, pinned: t.isPinned, state: (state?.count ?? 0) < 512_000 ? state : nil))
        }
        guard !tabs.isEmpty else { return nil }
        let active = c.activeTab.flatMap { a in c.tabs.firstIndex { $0 === a } } ?? 0
        return WindowState(frame: [f.minX, f.minY, f.width, f.height], tabs: tabs, active: min(active, tabs.count - 1),
                           fullscreen: w.styleMask.contains(.fullScreen))
    }

    func save() {
        // Back-to-front so the frontmost window is restored last (on top).
        let windows = BrowserWindowController.all.reversed().compactMap(snapshot(of:))
        if let data = try? JSONEncoder().encode(windows) { writeAtomically(data, to: fileURL) }
    }

    /// Restores the previous session; returns false if there was nothing to restore.
    @discardableResult
    func restore() -> Bool {
        guard let data = try? Data(contentsOf: fileURL),
              let windows = try? JSONDecoder().decode([WindowState].self, from: data), !windows.isEmpty else { return false }
        suspended = true
        for ws in windows { open(ws) }
        suspended = false
        return true
    }

    @discardableResult
    private func open(_ ws: WindowState) -> BrowserWindowController? {
        guard !ws.tabs.isEmpty else { return nil }
        var frame: NSRect? = nil
        if ws.frame.count == 4 {
            let r = NSRect(x: ws.frame[0], y: ws.frame[1], width: ws.frame[2], height: ws.frame[3])
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(r) }) { frame = r }
        }
        let c = BrowserWindowController(isPrivate: false, isPopup: false, frame: frame)
        for (i, t) in ws.tabs.enumerated() {
            guard let u = URL(string: t.url) else { continue }
            c.addRestoredTab(url: u, title: t.title, state: t.state, pinned: t.pinned, activate: i == ws.active)
        }
        if c.tabs.isEmpty { c.newTab(url: nil, activate: true) }
        c.showWindow(nil)
        if ws.fullscreen == true { c.window?.toggleFullScreen(nil) }
        return c
    }

    // MARK: Recently closed

    func recordClosedTab(url: URL, title: String, state: Data?, index: Int) {
        closedTabs.insert(ClosedTabEntry(url: url, title: title, state: state, index: index, closedAt: Date()), at: 0)
        if closedTabs.count > 25 { closedTabs.removeLast() }
    }

    func recordClosedWindow(_ c: BrowserWindowController) {
        guard let s = snapshot(of: c) else { return }
        closedWindows.insert(s, at: 0)
        if closedWindows.count > 10 { closedWindows.removeLast() }
        lastClosedWasWindow = true
    }

    private var lastClosedWasWindow = false

    func reopenLast(in browser: BrowserWindowController) {
        if lastClosedWasWindow, !closedWindows.isEmpty {
            let ws = closedWindows.removeFirst()
            lastClosedWasWindow = false
            open(ws)
            return
        }
        guard !closedTabs.isEmpty else {
            if !closedWindows.isEmpty { open(closedWindows.removeFirst()) }
            return
        }
        let e = closedTabs.removeFirst()
        browser.reopen(url: e.url, title: e.title, state: e.state, index: e.index)
    }

    func reopen(_ e: ClosedTabEntry, in browser: BrowserWindowController) {
        closedTabs.removeAll { $0.closedAt == e.closedAt && $0.url == e.url }
        browser.reopen(url: e.url, title: e.title, state: e.state, index: e.index)
    }

    func clearClosedTabs() {
        closedTabs.removeAll()
        closedWindows.removeAll()
    }
}

/// Imports bookmarks, history and favicons from Google Chrome's profile folder.
@MainActor
enum ChromeImporter {
    static var chromeDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome")
    }

    static var isChromeInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") != nil
    }

    /// The most recently used Chrome profile directory name.
    static func lastUsedProfile() -> String {
        if let data = try? Data(contentsOf: chromeDir.appendingPathComponent("Local State")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let profile = obj["profile"] as? [String: Any] {
            if let last = profile["last_used"] as? String, !last.isEmpty { return last }
        }
        return "Default"
    }

    static func run(window: NSWindow?, bookmarks: Bool, history: Bool, completion: @escaping @MainActor ([String: Any]) -> Void) {
        let profileDir = chromeDir.appendingPathComponent(lastUsedProfile())
        var summary: [String: Any] = ["bookmarks": 0, "history": 0, "favicons": 0]
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chromari-import-\(UUID().uuidString)")
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        var imported: [URL] = []
        if bookmarks {
            do {
                let data = try Data(contentsOf: profileDir.appendingPathComponent("Bookmarks"))
                summary["bookmarks"] = try BookmarkStore.shared.importChromeJSON(data)
                imported = (BookmarkStore.shared.bar.allURLs + BookmarkStore.shared.other.allURLs).compactMap(\.urlValue)
            } catch {
                summary["error"] = permissionMessage(error)
                completion(summary)
                return
            }
        }
        // Favicons for bookmarks.
        let favSrc = profileDir.appendingPathComponent("Favicons")
        let favCopy = tmp.appendingPathComponent("Favicons")
        if (try? fm.copyItem(at: favSrc, to: favCopy)) != nil {
            summary["favicons"] = FaviconStore.shared.importChromeFavicons(dbCopy: favCopy, pages: imported)
        }
        for u in imported where FaviconStore.shared.image(for: u) == nil { FaviconStore.shared.ensureIcon(for: u) }
        guard history else {
            try? fm.removeItem(at: tmp)
            completion(summary)
            return
        }
        let histCopy = tmp.appendingPathComponent("History")
        do {
            try fm.copyItem(at: profileDir.appendingPathComponent("History"), to: histCopy)
            HistoryStore.shared.importChrome(historyCopy: histCopy) { n in
                summary["history"] = n
                try? fm.removeItem(at: tmp)
                completion(summary)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            completion(summary)
        }
    }

    private static func permissionMessage(_ error: Error) -> String {
        let e = error as NSError
        if e.code == NSFileReadNoPermissionError || (e.underlyingErrors.first as NSError?)?.code == 1 {
            return "macOS blocked access to Chrome’s data. Allow Chromari when asked, or enable it in System Settings › Privacy & Security › App Management / Full Disk Access, then try again. You can also export bookmarks from Chrome as an HTML file and import that."
        }
        if e.code == NSFileReadNoSuchFileError { return "No Chrome profile was found on this Mac." }
        return e.localizedDescription
    }
}
