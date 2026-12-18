import WebKit
import UniformTypeIdentifiers

enum InternalScheme {
    static let name = "chromari"
    static let pages: Set<String> = ["newtab", "history", "downloads", "bookmarks", "settings", "extensions", "view-source"]

    static func url(_ page: String) -> URL { URL(string: "\(name)://\(page)")! }

    static func title(for url: URL) -> String {
        switch url.host ?? "" {
        case "settings": return "Settings"
        case "history": return "History"
        case "downloads": return "Downloads"
        case "bookmarks": return "Bookmarks"
        case "extensions": return "Extensions"
        case "newtab": return "New Tab"
        case "view-source": return "view-source"
        default: return url.absoluteString
        }
    }
}

/// Serves chromari:// pages from the app bundle.
@MainActor
final class InternalSchemeHandler: NSObject, WKURLSchemeHandler {
    static let shared = InternalSchemeHandler()
    private var viewSources: [String: (url: URL, text: String)] = [:]

    private var pagesDir: URL {
        Bundle.main.resourceURL!.appendingPathComponent("pages", isDirectory: true)
    }

    func registerViewSource(url: URL, text: String) -> URL {
        let id = UUID().uuidString
        viewSources[id] = (url, text)
        if viewSources.count > 20 { viewSources.removeValue(forKey: viewSources.keys.first!) }
        return URL(string: "\(InternalScheme.name)://view-source?id=\(id)")!
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let host = (url.host ?? "").lowercased()
        var data: Data?
        var mime = "text/html"

        switch host {
        case "resources":
            let name = (url.path as NSString).lastPathComponent
            data = try? Data(contentsOf: pagesDir.appendingPathComponent(name))
            mime = Self.mime(for: name)
        case "favicon":
            let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "url" }?.value
            if let t = target.flatMap(URL.init(string:)), let png = FaviconStore.shared.pngData(for: t) {
                data = png
            } else {
                let img = Icon.defaultFavicon(color: NSColor(hex: 0x5E5E5E))
                data = img.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
            }
            mime = "image/png"
        case "appicon":
            if let img = NSApp.applicationIconImage, let tiff = img.tiffRepresentation {
                data = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            }
            mime = "image/png"
        case "view-source":
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value ?? ""
            if let entry = viewSources[id] {
                data = Data(Self.viewSourceHTML(entry.url, entry.text).utf8)
            } else {
                data = Data("<p>Source not available.</p>".utf8)
            }
        case "about", "version", "chrome", "settings":
            data = try? Data(contentsOf: pagesDir.appendingPathComponent("settings.html"))
        default:
            if InternalScheme.pages.contains(host) {
                data = try? Data(contentsOf: pagesDir.appendingPathComponent("\(host).html"))
            }
        }

        let body = data ?? Data(Self.notFound(url).utf8)
        let response = URLResponse(url: url, mimeType: mime, expectedContentLength: body.count, textEncodingName: mime.hasPrefix("text") || mime.contains("javascript") ? "utf-8" : nil)
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    static func mime(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "css": return "text/css"
        case "js": return "text/javascript"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "json": return "application/json"
        default: return "text/html"
        }
    }

    static func notFound(_ url: URL) -> String {
        """
        <!doctype html><meta charset="utf-8"><title>\(url.absoluteString.htmlEscaped)</title>
        <style>body{font:15px -apple-system,sans-serif;margin:20vh auto;max-width:560px;color:#1f1f1f}@media(prefers-color-scheme:dark){body{background:#202124;color:#e3e3e3}}</style>
        <h2>This page isn’t available</h2><p>\(url.absoluteString.htmlEscaped) doesn’t exist.</p>
        """
    }

    static func viewSourceHTML(_ url: URL, _ text: String) -> String {
        var rows = ""
        for (i, line) in text.components(separatedBy: "\n").enumerated() {
            rows += "<tr><td class=n>\(i + 1)</td><td class=l>\(line.htmlEscaped)</td></tr>"
        }
        return """
        <!doctype html><meta charset="utf-8"><title>view-source:\(url.absoluteString.htmlEscaped)</title>
        <style>
        :root{color-scheme:light dark} body{margin:0;font:12px/1.45 ui-monospace,Menlo,monospace}
        table{border-collapse:collapse} td.n{color:#999;text-align:right;padding:0 10px 0 8px;user-select:none;vertical-align:top;border-right:1px solid #ddd}
        td.l{white-space:pre-wrap;word-break:break-all;padding-left:10px}
        .wrap label{font:13px -apple-system,sans-serif;position:sticky;top:0;display:block;background:Canvas;padding:6px 10px;border-bottom:1px solid #ddd}
        </style>
        <div class=wrap><label><input type=checkbox checked onchange="document.querySelectorAll('td.l').forEach(t=>t.style.whiteSpace=this.checked?'pre-wrap':'pre')"> Line wrap</label>
        <table>\(rows)</table></div>
        """
    }
}

/// JS ↔ native bridge for chromari:// pages only.
@MainActor
final class InternalBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = InternalBridge()

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        // Security: only our own pages may use the bridge.
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.protocol == InternalScheme.name,
              let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else {
            replyHandler(nil, "denied")
            return
        }
        let args = body["args"] as? [String: Any] ?? [:]
        let tab = (message.webView as? BrowserWebView)?.tab
        handle(cmd, args, tab: tab, reply: replyHandler)
    }

    /// Shows a panel as a sheet when possible, otherwise modally.
    private func present(_ panel: NSSavePanel, on window: NSWindow?, _ done: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let w = window ?? NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: w) { r in MainActor.assumeIsolated { done(r) } }
        } else {
            done(panel.runModal())
        }
    }

    private func handle(_ cmd: String, _ a: [String: Any], tab: Tab?, reply: @escaping @MainActor (Any?, String?) -> Void) {
        let window = tab?.controller?.window
        func ok(_ v: Any? = true) { reply(v, nil) }
        func int(_ k: String) -> Int? { (a[k] as? NSNumber)?.intValue }

        switch cmd {
        // MARK: History
        case "history.query":
            let before = (a["before"] as? NSNumber)?.doubleValue
            HistoryStore.shared.visits(search: a["q"] as? String ?? "", before: before, limit: int("limit") ?? 150) { ok($0) }
        case "history.delete":
            let ids = (a["ids"] as? [NSNumber] ?? []).map { $0.int64Value }
            HistoryStore.shared.deleteVisits(ids: ids) { ok() }
        case "data.clear":
            let types = a["types"] as? [String] ?? ["history"]
            let range = a["range"] as? String ?? "all"
            BrowsingData.clear(types: Set(types), range: range) { ok() }

        // MARK: Downloads
        case "downloads.list": ok(DownloadManager.shared.items.map { $0.json })
        case "downloads.open": if let id = a["id"] as? String { DownloadManager.shared.open(id) }; ok()
        case "downloads.show": if let id = a["id"] as? String { DownloadManager.shared.reveal(id) }; ok()
        case "downloads.remove": if let id = a["id"] as? String { DownloadManager.shared.remove(id) }; ok()
        case "downloads.cancel": if let id = a["id"] as? String { DownloadManager.shared.cancel(id) }; ok()
        case "downloads.retry": if let id = a["id"] as? String { DownloadManager.shared.retry(id) }; ok()
        case "downloads.clearAll": DownloadManager.shared.clearFinished(); ok()

        // MARK: Bookmarks
        case "bookmarks.tree":
            ok(BookmarkStore.shared.roots.map { $0.json() })
        case "bookmarks.create":
            let store = BookmarkStore.shared
            let parent = (a["parentId"] as? String).flatMap { store.node(id: $0) } ?? store.bar
            let n = store.add(title: a["title"] as? String ?? "", url: (a["url"] as? String).flatMap { URLFixer.fix($0)?.absoluteString ?? $0 }, to: parent, at: int("index"))
            ok(n.id)
        case "bookmarks.update":
            if let id = a["id"] as? String, let n = BookmarkStore.shared.node(id: id) {
                let url = (a["url"] as? String).flatMap { URLFixer.fix($0)?.absoluteString ?? $0 }
                BookmarkStore.shared.update(n, title: a["title"] as? String, url: url)
            }
            ok()
        case "bookmarks.remove":
            if let id = a["id"] as? String, let n = BookmarkStore.shared.node(id: id) { BookmarkStore.shared.remove(n) }
            ok()
        case "bookmarks.move":
            if let id = a["id"] as? String, let pid = a["parentId"] as? String,
               let n = BookmarkStore.shared.node(id: id), let p = BookmarkStore.shared.node(id: pid) {
                BookmarkStore.shared.move(n, to: p, index: int("index") ?? (p.children?.count ?? 0))
            }
            ok()
        case "bookmarks.importHTML":
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.html]
            present(panel, on: window) { r in
                guard r == .OK, let u = panel.url, let html = try? String(contentsOf: u, encoding: .utf8) else { ok(0); return }
                ok(BookmarkStore.shared.importHTML(html))
            }
        case "bookmarks.exportHTML":
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "bookmarks_\(DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .none).replacingOccurrences(of: "/", with: "_")).html"
            panel.allowedContentTypes = [.html]
            present(panel, on: window) { r in
                guard r == .OK, let u = panel.url else { ok(false); return }
                try? BookmarkStore.shared.exportHTML().write(to: u, atomically: true, encoding: .utf8)
                ok(true)
            }
        case "import.chrome":
            ChromeImporter.run(window: window, bookmarks: a["bookmarks"] as? Bool ?? true, history: a["history"] as? Bool ?? true) { summary in ok(summary) }

        // MARK: Settings
        case "settings.get": ok(Settings.shared.snapshot())
        case "settings.set":
            if let key = a["key"] as? String, let value = a["value"] { Settings.shared.set(key, value) }
            ok(Settings.shared.snapshot())
        case "settings.makeDefault":
            DefaultBrowser.makeDefault { ok(DefaultBrowser.isDefault) }
        case "settings.chooseDownloadDir":
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.directoryURL = Settings.shared.downloadDirectory
            present(panel, on: window) { r in
                if r == .OK, let u = panel.url { Settings.shared.downloadDirectory = u }
                ok(Settings.shared.downloadDirectory.path)
            }
        case "settings.choosePhoto":
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            present(panel, on: window) { r in
                if r == .OK, let u = panel.url, let img = NSImage(contentsOf: u) {
                    let dest = AppPaths.file("ProfilePhoto.png")
                    if let png = Avatar.squarePNG(img) { writeAtomically(png, to: dest); Settings.shared.profileImagePath = dest.path }
                }
                ok()
            }
        case "settings.removePhoto":
            Settings.shared.profileImagePath = nil
            ok()
        case "settings.clearPermission":
            if let key = a["key"] as? String {
                let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                if parts.count == 2 { Settings.shared.setPermission(parts[0], parts[1], nil) }
            }
            ok(Settings.shared.snapshot())
        case "settings.clearZooms":
            Settings.shared.clearSiteZooms()
            ok(Settings.shared.snapshot())

        // MARK: Extensions
        case "extensions.list": ok(ExtensionManager.shared.listJSON())
        case "extensions.available":
            ExtensionManager.shared.availableSafariExtensions { ok($0) }
        case "extensions.install":
            if let path = a["path"] as? String {
                ExtensionManager.shared.install(path: path, source: a["source"] as? String ?? "safari", window: window) { err in reply(err == nil, err) }
            } else { ok(false) }
        case "extensions.loadUnpacked":
            ExtensionManager.shared.chooseUnpacked(window: window) { err in reply(err == nil, err) }
        case "extensions.setEnabled":
            if let id = a["id"] as? String { ExtensionManager.shared.setEnabled(id, a["enabled"] as? Bool ?? true) }
            ok()
        case "extensions.setPinned":
            if let id = a["id"] as? String { ExtensionManager.shared.setPinned(id, a["pinned"] as? Bool ?? true) }
            ok()
        case "extensions.setPrivate":
            if let id = a["id"] as? String { ExtensionManager.shared.setAllowedInIncognito(id, a["allowed"] as? Bool ?? false) }
            ok()
        case "extensions.remove":
            if let id = a["id"] as? String { ExtensionManager.shared.remove(id) }
            ok()
        case "extensions.options":
            if let id = a["id"] as? String { ExtensionManager.shared.openOptions(id) }
            ok()

        // MARK: New tab page
        case "ntp.data":
            NewTabData.load { ok($0) }
        case "ntp.addShortcut":
            NewTabData.add(title: a["title"] as? String ?? "", url: a["url"] as? String ?? "")
            NewTabData.load { ok($0) }
        case "ntp.removeShortcut":
            NewTabData.remove(url: a["url"] as? String ?? "")
            NewTabData.load { ok($0) }

        // MARK: Navigation from internal pages
        case "app.open":
            guard let s = a["url"] as? String, let url = URLFixer.fix(s) ?? URL(string: s) else { ok(false); return }
            let disposition = a["disposition"] as? String ?? "current"
            if let tab, let c = tab.controller {
                switch disposition {
                case "newTab": c.openInNewTab(url, from: tab, foreground: false)
                case "foregroundTab": c.openInNewTab(url, from: tab, foreground: true)
                case "newWindow": c.openInNewWindow(url, isPrivate: false)
                case "incognito": c.openInNewWindow(url, isPrivate: true)
                default: tab.load(url)
                }
            }
            ok()
        case "app.search":
            if let q = a["q"] as? String, let tab { tab.load(URLFixer.destination(for: q), typed: true, httpFallback: URLFixer.fix(q) != nil && !q.contains("://")) }
            ok()
        default:
            reply(nil, "unknown command \(cmd)")
        }
    }

    /// Pushes an event to all open internal pages of a kind (e.g. live download progress).
    static func broadcast(page: String, event: String, detail: Any) {
        let js = "window.dispatchEvent(new CustomEvent(\(jsonString(event)), { detail: \(jsonString(detail)) }))"
        for c in BrowserWindowController.all {
            for t in c.tabs where t.webView.url?.isInternal == true && t.webView.url?.host == page {
                t.webView.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }
}

/// Shortcuts shown on the chromari://newtab page.
@MainActor
enum NewTabData {
    static func load(_ done: @escaping @MainActor ([String: Any]) -> Void) {
        let engine = Settings.shared.searchEngine
        if let custom = UserDefaults.standard.array(forKey: "ntpShortcuts") as? [[String: String]] {
            done(["shortcuts": custom, "custom": true, "engine": engine.name])
            return
        }
        HistoryStore.shared.mostVisited(limit: 8) { list in
            let items = list.map { ["title": $0.title.isEmpty ? (URL(string: $0.url)?.displayHost ?? $0.url) : $0.title, "url": $0.url] }
            done(["shortcuts": items, "custom": false, "engine": engine.name])
        }
    }

    static func add(title: String, url: String) {
        guard let u = URLFixer.fix(url) else { return }
        var list = UserDefaults.standard.array(forKey: "ntpShortcuts") as? [[String: String]] ?? []
        list.append(["title": title.isEmpty ? u.displayHost : title, "url": u.absoluteString])
        UserDefaults.standard.set(Array(list.prefix(10)), forKey: "ntpShortcuts")
        FaviconStore.shared.ensureIcon(for: u)
    }

    static func remove(url: String) {
        var list = UserDefaults.standard.array(forKey: "ntpShortcuts") as? [[String: String]] ?? []
        list.removeAll { $0["url"] == url }
        UserDefaults.standard.set(list, forKey: "ntpShortcuts")
    }
}

/// "Delete browsing data".
@MainActor
enum BrowsingData {
    static func since(_ range: String) -> Date? {
        let now = Date()
        switch range {
        case "hour": return now.addingTimeInterval(-3600)
        case "day": return now.addingTimeInterval(-86400)
        case "week": return now.addingTimeInterval(-86400 * 7)
        case "month": return now.addingTimeInterval(-86400 * 28)
        default: return nil
        }
    }

    static func clear(types: Set<String>, range: String, completion: @escaping @MainActor () -> Void) {
        let date = since(range)
        let group = DispatchGroup()
        if types.contains("history") {
            group.enter()
            HistoryStore.shared.clear(since: date) { group.leave() }
            SessionStore.shared.clearClosedTabs()
        }
        if types.contains("downloads") { DownloadManager.shared.clearFinished() }
        var wkTypes = Set<String>()
        if types.contains("cookies") {
            wkTypes.formUnion([WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage,
                               WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeWebSQLDatabases, WKWebsiteDataTypeServiceWorkerRegistrations,
                               WKWebsiteDataTypeFileSystem, WKWebsiteDataTypeSearchFieldRecentSearches, WKWebsiteDataTypeHashSalt,
                               WKWebsiteDataTypeMediaKeys])
        }
        if types.contains("cache") {
            wkTypes.formUnion([WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache,
                               WKWebsiteDataTypeOfflineWebApplicationCache])
            FaviconStore.shared.clearAll()
        }
        if !wkTypes.isEmpty {
            group.enter()
            WKWebsiteDataStore.default().removeData(ofTypes: wkTypes, modifiedSince: date ?? .distantPast) { group.leave() }
        }
        group.notify(queue: .main) { completion() }
    }
}

@MainActor
enum Avatar {
    static func squarePNG(_ img: NSImage, size: Int = 128) -> Data? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let s = img.size
        let side = min(s.width, s.height)
        let src = NSRect(x: (s.width - side) / 2, y: (s.height - side) / 2, width: side, height: side)
        img.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: src, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// The toolbar avatar: profile photo, or a colored circle with the initial.
    static func image(diameter: CGFloat, isPrivate: Bool, palette: Palette) -> NSImage {
        let photo = Settings.shared.profileImagePath.flatMap { NSImage(contentsOfFile: $0) }
        let name = Settings.shared.profileName
        return NSImage(size: NSSize(width: diameter, height: diameter), flipped: true) { r in
            let circle = NSBezierPath(ovalIn: r)
            if isPrivate {
                Icon.draw(Icon.incognito, in: r, color: palette.icon)
                return true
            }
            if let photo {
                NSGraphicsContext.saveGraphicsState()
                circle.addClip()
                photo.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                NSColor(hex: 0x0B57D0).setFill()
                circle.fill()
                let initial = String(name.prefix(1)).uppercased()
                let font = NSFont.systemFont(ofSize: diameter * 0.55, weight: .medium)
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
                let sz = (initial as NSString).size(withAttributes: attrs)
                (initial as NSString).draw(at: NSPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2), withAttributes: attrs)
            }
            return true
        }
    }
}
