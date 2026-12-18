import WebKit

/// Safari Web Extensions (and unpacked WebExtensions) via WebKit's WKWebExtension API.
@MainActor
final class ExtensionManager: NSObject, WKWebExtensionControllerDelegate {
    static let shared = ExtensionManager()

    struct Record: Codable {
        var id: String
        var path: String
        var source: String      // "safari" (app extension bundle) or "unpacked"
        var enabled: Bool
        var incognito: Bool
        var name: String
    }

    let controller: WKWebExtensionController?
    private(set) var records: [Record] = []
    private(set) var contexts: [String: WKWebExtensionContext] = [:]
    private var loadErrors: [String: String] = [:]
    private let fileURL = AppPaths.file("Extensions.json")

    var hasExtensions: Bool { !records.isEmpty }

    private override init() {
        controller = WKWebExtensionController(configuration: .default())
        super.init()
        controller?.delegate = self
        if let data = try? Data(contentsOf: fileURL), let r = try? JSONDecoder().decode([Record].self, from: data) {
            records = r
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) { writeAtomically(data, to: fileURL) }
    }

    private func notify() {
        NotificationCenter.default.post(name: .extensionsChanged, object: nil)
        InternalBridge.broadcast(page: "extensions", event: "extensions-changed", detail: listJSON())
    }

    // MARK: Loading

    func loadAll() {
        for r in records where r.enabled { load(r) }
    }

    private func makeExtension(_ r: Record) async throws -> WKWebExtension {
        if r.source == "safari" {
            guard let bundle = Bundle(path: r.path) else {
                throw NSError(domain: "Chromari", code: 2, userInfo: [NSLocalizedDescriptionKey: "Extension bundle not found at \(r.path)"])
            }
            return try await WKWebExtension(appExtensionBundle: bundle)
        }
        return try await WKWebExtension(resourceBaseURL: URL(fileURLWithPath: r.path, isDirectory: true))
    }

    private func load(_ r: Record) {
        guard let controller, contexts[r.id] == nil else { return }
        Task { @MainActor in
            do {
                let ext = try await makeExtension(r)
                let ctx = WKWebExtensionContext(for: ext)
                ctx.uniqueIdentifier = r.id
                ctx.isInspectable = true
                ctx.hasAccessToPrivateData = r.incognito
                grantRequested(ctx)
                try controller.load(ctx)
                contexts[r.id] = ctx
                loadErrors[r.id] = nil
                if let i = records.firstIndex(where: { $0.id == r.id }), let name = ext.displayName, records[i].name != name {
                    records[i].name = name
                    save()
                }
                // Tell the extension about windows and tabs that already exist.
                for w in BrowserWindowController.all {
                    ctx.didOpenWindow(w)
                    for t in w.tabs { ctx.didOpenTab(t) }
                }
                if let w = BrowserWindowController.current {
                    ctx.didFocusWindow(w)
                    if let t = w.activeTab { ctx.didActivateTab(t, previousActiveTab: nil) }
                }
            } catch {
                loadErrors[r.id] = error.localizedDescription
                NSLog("Chromari: failed to load extension \(r.name): \(error)")
            }
            refreshToolbars()
            notify()
        }
    }

    private func grantRequested(_ ctx: WKWebExtensionContext) {
        let ext = ctx.webExtension
        for p in ext.requestedPermissions { ctx.setPermissionStatus(.grantedExplicitly, for: p) }
        let optional = ext.optionalPermissionMatchPatterns
        for m in ext.allRequestedMatchPatterns where !optional.contains(m) {
            ctx.setPermissionStatus(.grantedExplicitly, for: m)
        }
        for m in ext.requestedPermissionMatchPatterns { ctx.setPermissionStatus(.grantedExplicitly, for: m) }
    }

    private func unload(_ id: String) {
        guard let ctx = contexts.removeValue(forKey: id) else { return }
        try? controller?.unload(ctx)
    }

    // MARK: Install / remove

    func install(path: String, source: String, window: NSWindow?, completion: @escaping @MainActor (String?) -> Void) {
        if let existing = records.first(where: { $0.path == path }) {
            setEnabled(existing.id, true)
            completion(nil)
            return
        }
        let record = Record(id: UUID().uuidString, path: path, source: source, enabled: true, incognito: false, name: (path as NSString).lastPathComponent)
        Task { @MainActor in
            do {
                let ext = try await makeExtension(record)
                let name = ext.displayName ?? record.name
                let warnings = Self.describePermissions(ext)
                let alert = NSAlert()
                alert.messageText = "Add “\(name)”?"
                alert.informativeText = warnings.isEmpty ? "This extension doesn’t require special permissions." : "It can:\n• " + warnings.joined(separator: "\n• ")
                if let icon = ext.icon(for: CGSize(width: 64, height: 64)) { alert.icon = icon }
                alert.addButton(withTitle: "Add extension")
                alert.addButton(withTitle: "Cancel")
                let handle: (NSApplication.ModalResponse) -> Void = { r in
                    guard r == .alertFirstButtonReturn else { completion("cancelled"); return }
                    var rec = record
                    rec.name = name
                    self.records.append(rec)
                    self.save()
                    var pinned = Settings.shared.pinnedExtensions
                    if !pinned.contains(rec.id) { pinned.append(rec.id); Settings.shared.pinnedExtensions = pinned }
                    self.load(rec)
                    completion(nil)
                }
                if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
            } catch {
                completion(error.localizedDescription)
            }
        }
    }

    static func describePermissions(_ ext: WKWebExtension) -> [String] {
        var out: [String] = []
        let patterns = ext.allRequestedMatchPatterns.subtracting(ext.optionalPermissionMatchPatterns)
        if patterns.contains(where: { $0.matchesAllHosts || $0.matchesAllURLs }) {
            out.append("Read and change all your data on all websites")
        } else if !patterns.isEmpty {
            let hosts = patterns.compactMap { $0.host }.prefix(4).joined(separator: ", ")
            out.append("Read and change your data on \(hosts)\(patterns.count > 4 ? " and more" : "")")
        }
        let perms = ext.requestedPermissions
        if perms.contains(.tabs) || perms.contains(.webNavigation) { out.append("Read your browsing history") }
        if perms.contains(.cookies) { out.append("Read and change cookies") }
        if perms.contains(.declarativeNetRequest) || perms.contains(.declarativeNetRequestWithHostAccess) { out.append("Block content on any page") }
        if perms.contains(.nativeMessaging) { out.append("Communicate with cooperating native applications") }
        if perms.contains(.clipboardWrite) { out.append("Modify data you copy and paste") }
        return out
    }

    func chooseUnpacked(window: NSWindow?, completion: @escaping @MainActor (String?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Select the extension directory (the folder containing manifest.json)."
        let handle: (NSApplication.ModalResponse) -> Void = { r in
            guard r == .OK, let url = panel.url else { completion("cancelled"); return }
            guard FileManager.default.fileExists(atPath: url.appendingPathComponent("manifest.json").path) else {
                completion("Manifest file is missing or unreadable."); return
            }
            self.install(path: url.path, source: "unpacked", window: window, completion: completion)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handle) } else { handle(panel.runModal()) }
    }

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].enabled = enabled
        save()
        if enabled { load(records[i]) } else { unload(id) }
        refreshToolbars()
        notify()
    }

    func setAllowedInIncognito(_ id: String, _ allowed: Bool) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].incognito = allowed
        contexts[id]?.hasAccessToPrivateData = allowed
        save()
        notify()
    }

    func setPinned(_ id: String, _ pinned: Bool) {
        var list = Settings.shared.pinnedExtensions
        list.removeAll { $0 == id }
        if pinned { list.append(id) }
        Settings.shared.pinnedExtensions = list
        refreshToolbars()
        notify()
    }

    func remove(_ id: String) {
        unload(id)
        records.removeAll { $0.id == id }
        save()
        setPinned(id, false)
        refreshToolbars()
        notify()
    }

    func openOptions(_ id: String) {
        guard let ctx = contexts[id], let url = ctx.optionsPageURL else { return }
        BrowserWindowController.current?.openInNewTab(url, from: nil, foreground: true)
    }

    // MARK: Discovery

    func availableSafariExtensions(_ done: @escaping @MainActor ([[String: Any]]) -> Void) {
        let installed = Set(records.map(\.path))
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [[String: Any]] = []
            let fm = FileManager.default
            var appDirs = [URL(fileURLWithPath: "/Applications"), fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
            if let subs = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: "/Applications"), includingPropertiesForKeys: nil) {
                appDirs += subs.filter { $0.pathExtension.isEmpty }
            }
            var seen = Set<String>()
            for dir in appDirs {
                guard let apps = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
                for app in apps where app.pathExtension == "app" {
                    let plugins = app.appendingPathComponent("Contents/PlugIns")
                    guard let exts = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) else { continue }
                    for appex in exts where appex.pathExtension == "appex" {
                        guard let info = NSDictionary(contentsOf: appex.appendingPathComponent("Contents/Info.plist")) as? [String: Any],
                              let ext = info["NSExtension"] as? [String: Any],
                              (ext["NSExtensionPointIdentifier"] as? String) == "com.apple.Safari.web-extension",
                              seen.insert(appex.path).inserted else { continue }
                        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? appex.deletingPathExtension().lastPathComponent
                        found.append(["name": name, "path": appex.path, "app": app.deletingPathExtension().lastPathComponent,
                                      "appPath": app.path, "installed": installed.contains(appex.path)])
                    }
                }
            }
            DispatchQueue.main.async { done(found) }
        }
    }

    func listJSON() -> [[String: Any]] {
        let pinned = Set(Settings.shared.pinnedExtensions)
        return records.map { r in
            let ctx = contexts[r.id]
            var d: [String: Any] = ["id": r.id, "name": r.name, "path": r.path, "source": r.source, "enabled": r.enabled,
                                    "incognito": r.incognito, "pinned": pinned.contains(r.id), "loaded": ctx != nil]
            if let ext = ctx?.webExtension {
                d["version"] = ext.displayVersion ?? ext.version ?? ""
                d["description"] = ext.displayDescription ?? ""
                d["hasOptions"] = ctx?.optionsPageURL != nil
                d["permissions"] = Self.describePermissions(ext)
                if let icon = ext.icon(for: CGSize(width: 48, height: 48)), let tiff = icon.tiffRepresentation,
                   let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    d["icon"] = "data:image/png;base64," + png.base64EncodedString()
                }
                let errs = (ext.errors + (ctx?.errors ?? [])).map { $0.localizedDescription }
                if !errs.isEmpty { d["errors"] = Array(Set(errs)) }
            }
            if let e = loadErrors[r.id] { d["errors"] = [e] }
            return d
        }
    }

    // MARK: Toolbar

    func refreshToolbars() {
        for w in BrowserWindowController.all { w.refreshExtensionButtons() }
    }

    func toolbarButtons(for browser: BrowserWindowController) -> [ToolbarButton] {
        var out: [ToolbarButton] = []
        let tab = browser.activeTab
        for id in Settings.shared.pinnedExtensions {
            guard let ctx = contexts[id], records.first(where: { $0.id == id })?.enabled == true else { continue }
            if browser.isPrivate && !ctx.hasAccessToPrivateData { continue }
            let b = ToolbarButton(frame: NSRect(x: 0, y: 0, width: 34, height: 34))
            let action = tab.flatMap { ctx.action(for: $0) } ?? ctx.action(for: nil)
            b.image = action?.icon(for: CGSize(width: 16, height: 16)) ?? ctx.webExtension.actionIcon(for: CGSize(width: 16, height: 16)) ?? ctx.webExtension.icon(for: CGSize(width: 16, height: 16))
            b.iconSize = 16
            b.badge = action?.badgeText
            b.isEnabled = action?.isEnabled ?? true
            b.toolTipText = action?.label ?? ctx.webExtension.displayName
            b.identifier = NSUserInterfaceItemIdentifier(id)
            b.onClick = { [weak browser] _ in
                guard let browser, let t = browser.activeTab else { return }
                ctx.performAction(for: t)
            }
            b.menuProvider = { [weak self] in self?.menu(forExtension: id, browser: browser) }
            out.append(b)
        }
        return out
    }

    private func menu(forExtension id: String, browser: BrowserWindowController) -> NSMenu {
        let m = NSMenu()
        let name = records.first { $0.id == id }?.name ?? "Extension"
        let title = NSMenuItem(title: name, action: nil, keyEquivalent: "")
        title.isEnabled = false
        m.addItem(title)
        m.addItem(.separator())
        let unpin = NSMenuItem(title: "Unpin", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
        let t1 = BlockMenuTarget { [weak self] in self?.setPinned(id, false) }
        unpin.target = t1; unpin.representedObject = t1
        m.addItem(unpin)
        if contexts[id]?.optionsPageURL != nil {
            let opt = NSMenuItem(title: "Options", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
            let t2 = BlockMenuTarget { [weak self] in self?.openOptions(id) }
            opt.target = t2; opt.representedObject = t2
            m.addItem(opt)
        }
        let manage = NSMenuItem(title: "Manage Extension", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
        let t3 = BlockMenuTarget { [weak browser] in browser?.openSingleton(InternalScheme.url("extensions")) }
        manage.target = t3; manage.representedObject = t3
        m.addItem(manage)
        return m
    }

    /// The puzzle-piece menu.
    func extensionsMenu(for browser: BrowserWindowController) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        let pinned = Set(Settings.shared.pinnedExtensions)
        let enabled = records.filter(\.enabled)
        if enabled.isEmpty {
            let none = NSMenuItem(title: "No extensions enabled", action: nil, keyEquivalent: "")
            none.isEnabled = false
            m.addItem(none)
        }
        for r in enabled {
            guard let ctx = contexts[r.id] else { continue }
            let item = NSMenuItem(title: r.name, action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
            let t = BlockMenuTarget { [weak browser] in
                guard let tab = browser?.activeTab else { return }
                ctx.performAction(for: tab)
            }
            item.target = t; item.representedObject = t
            item.image = (ctx.webExtension.icon(for: CGSize(width: 16, height: 16)) ?? Icon.template(Icon.extensions)).resized(16)
            let sub = NSMenu()
            let pin = NSMenuItem(title: pinned.contains(r.id) ? "Unpin from toolbar" : "Pin to toolbar", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
            let pt = BlockMenuTarget { [weak self] in self?.setPinned(r.id, !pinned.contains(r.id)) }
            pin.target = pt; pin.representedObject = pt
            sub.addItem(pin)
            let run = NSMenuItem(title: "Open", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
            run.target = t; run.representedObject = t
            sub.insertItem(run, at: 0)
            if ctx.optionsPageURL != nil {
                let opt = NSMenuItem(title: "Options", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
                let ot = BlockMenuTarget { [weak self] in self?.openOptions(r.id) }
                opt.target = ot; opt.representedObject = ot
                sub.addItem(opt)
            }
            item.submenu = sub
            m.addItem(item)
        }
        m.addItem(.separator())
        let manage = NSMenuItem(title: "Manage Extensions", action: #selector(BlockMenuTarget.run(_:)), keyEquivalent: "")
        let mt = BlockMenuTarget { [weak browser] in browser?.openSingleton(InternalScheme.url("extensions")) }
        manage.target = mt; manage.representedObject = mt
        manage.image = Icon.template(Icon.settings)
        m.addItem(manage)
        return m
    }

    // MARK: Hooks from the browser

    func tabChanged(_ tab: Tab, _ change: TabChange, in browser: BrowserWindowController) {
        guard let controller, !contexts.isEmpty else { return }
        var props: WKWebExtension.TabChangedProperties = []
        if change.contains(.title) { props.insert(.title) }
        if change.contains(.url) { props.insert(.URL) }
        if change.contains(.loading) { props.insert(.loading) }
        if change.contains(.audio) { props.formUnion([.playingAudio, .muted]) }
        if change.contains(.zoom) { props.insert(.zoomFactor) }
        if change.contains(.pinned) { props.insert(.pinned) }
        if !props.isEmpty { controller.didChangeTabProperties(props, for: tab) }
        if change.contains(.url) || change.contains(.loading) {
            if browser.activeTab === tab { browser.refreshExtensionButtons() }
        }
    }

    func performCommand(for event: NSEvent) -> Bool {
        for ctx in contexts.values where ctx.performCommand(for: event) { return true }
        return false
    }

    func contextMenuItems(for tab: Tab) -> [NSMenuItem] {
        contexts.values.flatMap { $0.menuItems(for: tab) }
    }

    // MARK: WKWebExtensionControllerDelegate

    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor extensionContext: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        BrowserWindowController.all.filter { !$0.isPrivate || extensionContext.hasAccessToPrivateData }
    }

    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor extensionContext: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let c = BrowserWindowController.current, !c.isPrivate || extensionContext.hasAccessToPrivateData else { return nil }
        return c
    }

    func webExtensionController(_ controller: WKWebExtensionController, openNewTabUsing configuration: WKWebExtension.TabConfiguration,
                                for extensionContext: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        let browser = (configuration.window as? BrowserWindowController) ?? BrowserWindowController.current ?? BrowserWindowController.newWindow(isPrivate: false, urls: [])
        let tab = browser.newTab(url: configuration.url, activate: configuration.shouldBeActive, index: configuration.index)
        if configuration.shouldBePinned { browser.setPinned(tab, true) }
        if configuration.shouldBeMuted { tab.setMuted(true) }
        browser.showWindow(nil)
        completionHandler(tab, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
                                for extensionContext: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any WKWebExtensionWindow)?, (any Error)?) -> Void) {
        let browser = BrowserWindowController.newWindow(isPrivate: configuration.shouldBePrivate, urls: configuration.tabURLs)
        for t in configuration.tabs {
            if let tab = t as? Tab, let from = tab.controller {
                from.removeTabForTransfer(tab)
                browser.insertTransferred(tab, at: browser.tabs.count)
                if from.tabs.isEmpty { from.window?.close() }
            }
        }
        if configuration.frame != .null && configuration.frame.width > 0 { browser.window?.setFrame(configuration.frame, display: true) }
        browser.showWindow(nil)
        completionHandler(browser, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, openOptionsPageFor extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        if let url = extensionContext.optionsPageURL {
            (BrowserWindowController.current ?? BrowserWindowController.newWindow(isPrivate: false, urls: [])).openInNewTab(url, from: nil, foreground: true)
        }
        completionHandler(nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping @MainActor (Set<WKWebExtension.Permission>, Date?) -> Void) {
        let name = extensionContext.webExtension.displayName ?? "An extension"
        Dialogs.confirm("“\(name)” requests additional permissions", permissions.map(\.rawValue).sorted().joined(separator: ", "), ok: "Allow") { ok in
            completionHandler(ok ? permissions : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionToAccess urls: Set<URL>,
                                in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping @MainActor (Set<URL>, Date?) -> Void) {
        let name = extensionContext.webExtension.displayName ?? "An extension"
        let hosts = Set(urls.compactMap(\.host)).sorted().prefix(5).joined(separator: ", ")
        Dialogs.confirm("Allow “\(name)” to read and change data on these sites?", hosts, ok: "Allow") { ok in
            completionHandler(ok ? urls : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping @MainActor (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
        let name = extensionContext.webExtension.displayName ?? "An extension"
        let list = matchPatterns.map(\.string).sorted().prefix(5).joined(separator: "\n")
        Dialogs.confirm("Allow “\(name)” to access these sites?", list, ok: "Allow") { ok in
            completionHandler(ok ? matchPatterns : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, didUpdate action: WKWebExtension.Action, forExtensionContext context: WKWebExtensionContext) {
        refreshToolbars()
    }

    func webExtensionController(_ controller: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        guard let browser = BrowserWindowController.current, let popover = action.popupPopover else {
            completionHandler(NSError(domain: "Chromari", code: 3, userInfo: [NSLocalizedDescriptionKey: "No window"]))
            return
        }
        let id = contexts.first { $0.value === context }?.key ?? ""
        let anchor: NSView = browser.toolbar.extensionActionButtons.first { $0.identifier?.rawValue == id } ?? browser.toolbar.extensionsButton
        if anchor.isHidden || anchor.window == nil {
            popover.show(relativeTo: browser.toolbar.menuButton.bounds, of: browser.toolbar.menuButton, preferredEdge: .minY)
        } else {
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        }
        completionHandler(nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, sendMessage message: Any, toApplicationWithIdentifier applicationIdentifier: String?,
                                for extensionContext: WKWebExtensionContext, replyHandler: @escaping @MainActor (Any?, (any Error)?) -> Void) {
        replyHandler(nil, NSError(domain: "Chromari", code: 4, userInfo: [NSLocalizedDescriptionKey: "Native messaging is not available in Chromari."]))
    }

    func webExtensionController(_ controller: WKWebExtensionController, connectUsing port: WKWebExtension.MessagePort,
                                for extensionContext: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        completionHandler(NSError(domain: "Chromari", code: 4, userInfo: [NSLocalizedDescriptionKey: "Native messaging is not available in Chromari."]))
    }
}

// MARK: - Tab ↔ WKWebExtensionTab

extension Tab: WKWebExtensionTab {
    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { controller }
    func indexInWindow(for context: WKWebExtensionContext) -> Int { controller?.tabs.firstIndex { $0 === self } ?? NSNotFound }
    func parentTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { opener }
    func webView(for context: WKWebExtensionContext) -> WKWebView? { webView }
    func title(for context: WKWebExtensionContext) -> String? { title }
    func isPinned(for context: WKWebExtensionContext) -> Bool { isPinned }
    func setPinned(_ pinned: Bool, for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        controller?.setPinned(self, pinned)
        completionHandler(nil)
    }
    func isPlayingAudio(for context: WKWebExtensionContext) -> Bool { isAudible }
    func isMuted(for context: WKWebExtensionContext) -> Bool { isMuted }
    func setMuted(_ muted: Bool, for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        setMuted(muted)
        completionHandler(nil)
    }
    func size(for context: WKWebExtensionContext) -> CGSize { webView.bounds.size }
    func zoomFactor(for context: WKWebExtensionContext) -> Double { zoom }
    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        setZoom(zoomFactor)
        completionHandler(nil)
    }
    func url(for context: WKWebExtensionContext) -> URL? { url }
    func pendingURL(for context: WKWebExtensionContext) -> URL? { isLoading ? webView.url : nil }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !isLoading }
    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        load(url)
        completionHandler(nil)
    }
    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        reload(fromOrigin: fromOrigin)
        completionHandler(nil)
    }
    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        webView.goBack()
        completionHandler(nil)
    }
    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        webView.goForward()
        completionHandler(nil)
    }
    func activate(for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        controller?.select(self)
        controller?.window?.makeKeyAndOrderFront(nil)
        completionHandler(nil)
    }
    func isSelected(for context: WKWebExtensionContext) -> Bool { controller?.activeTab === self }
    func setSelected(_ selected: Bool, for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        if selected { controller?.select(self) }
        completionHandler(nil)
    }
    func duplicate(using configuration: WKWebExtension.TabConfiguration, for context: WKWebExtensionContext,
                   completionHandler: @escaping @MainActor ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        let t = controller?.duplicate(self, activate: configuration.shouldBeActive)
        completionHandler(t, nil)
    }
    func close(for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        controller?.closeTab(self)
        completionHandler(nil)
    }
    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool { true }
    func takeSnapshot(using configuration: WKSnapshotConfiguration, for context: WKWebExtensionContext,
                      completionHandler: @escaping @MainActor (NSImage?, (any Error)?) -> Void) {
        webView.takeSnapshot(with: configuration) { img, err in completionHandler(img, err) }
    }
}

// MARK: - Window ↔ WKWebExtensionWindow

extension BrowserWindowController: WKWebExtensionWindow {
    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { tabs }
    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { activeTab }
    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { isPopup ? .popup : .normal }
    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let w = window else { return .normal }
        if w.isMiniaturized { return .minimized }
        if w.styleMask.contains(.fullScreen) { return .fullscreen }
        if w.isZoomed { return .maximized }
        return .normal
    }
    func setWindowState(_ state: WKWebExtension.WindowState, for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        guard let w = window else { completionHandler(nil); return }
        switch state {
        case .minimized: w.miniaturize(nil)
        case .maximized: if !w.isZoomed { w.zoom(nil) }
        case .fullscreen: if !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        default:
            if w.isMiniaturized { w.deminiaturize(nil) }
            if w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        }
        completionHandler(nil)
    }
    func isPrivate(for context: WKWebExtensionContext) -> Bool { isPrivate }
    func screenFrame(for context: WKWebExtensionContext) -> CGRect { window?.screen?.frame ?? NSScreen.main?.frame ?? .zero }
    func frame(for context: WKWebExtensionContext) -> CGRect { window?.frame ?? .zero }
    func setFrame(_ frame: CGRect, for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        window?.setFrame(frame, display: true, animate: false)
        completionHandler(nil)
    }
    func focus(for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        completionHandler(nil)
    }
    func close(for context: WKWebExtensionContext, completionHandler: @escaping @MainActor ((any Error)?) -> Void) {
        window?.performClose(nil)
        completionHandler(nil)
    }
}
