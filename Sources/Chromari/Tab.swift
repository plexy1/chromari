import WebKit

struct TabChange: OptionSet {
    let rawValue: Int
    static let title = TabChange(rawValue: 1 << 0)
    static let url = TabChange(rawValue: 1 << 1)
    static let loading = TabChange(rawValue: 1 << 2)
    static let favicon = TabChange(rawValue: 1 << 3)
    static let audio = TabChange(rawValue: 1 << 4)
    static let navigation = TabChange(rawValue: 1 << 5)
    static let progress = TabChange(rawValue: 1 << 6)
    static let zoom = TabChange(rawValue: 1 << 7)
    static let pinned = TabChange(rawValue: 1 << 8)
    static let all = TabChange(rawValue: 0xFFFF)
}

enum SecurityLevel { case none, secure, insecure, internalPage, file, certError, extensionPage }

/// Pending state for tabs restored lazily (loaded when first shown).
struct PendingRestore {
    var url: URL
    var title: String
    var interactionState: Data?
}

@MainActor
final class Tab: NSObject {
    let id = UUID()
    let webView: BrowserWebView
    let isPrivate: Bool
    weak var controller: BrowserWindowController?
    weak var opener: Tab?

    private(set) var favicon: NSImage?
    private(set) var isLoading = false
    private(set) var progress: Double = 0
    private(set) var hasCommitted = false
    var isPinned = false { didSet { if oldValue != isPinned { notify(.pinned) } } }
    private(set) var isAudible = false
    private(set) var isMuted = false
    var pendingRestore: PendingRestore?
    var lastActivated = Date()
    /// What the user typed in the omnibox for this tab but has not committed.
    var omniboxEditText: String?
    var hoveredLink: String = ""
    private(set) var showingErrorPage = false

    private var observations: [NSKeyValueObservation] = []
    private var audioKVO: StringKVO?
    private var typedNavigationURL: URL?
    private var httpsFallback: URL?
    private var lastRecordedURL: URL?
    private var pendingDialogs: [() -> Void] = []
    private static var certExceptions = Set<String>()
    private static var proceedTokens: [String: URL] = [:]

    init(webView: BrowserWebView, isPrivate: Bool) {
        self.webView = webView
        self.isPrivate = isPrivate
        super.init()
        webView.tab = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.isInspectable = true
        webView.setValue(false, forKey: "drawsBackground")
        observe()
        // A pre-warmed or opener-created view may already have state.
        isLoading = webView.isLoading
        if webView.url != nil { hasCommitted = true }
        updateFavicon()
    }

    convenience init(profile: WebProfile) {
        self.init(webView: profile.makeWebView(), isPrivate: profile.isPrivate)
    }

    private func observe() {
        let wv = webView
        observations = [
            wv.observe(\.title, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.titleChanged() }
            },
            wv.observe(\.url, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.urlChanged() }
            },
            wv.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isLoading = wv.isLoading
                    self.notify(.loading)
                }
            },
            wv.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    self?.progress = wv.estimatedProgress
                    self?.notify(.progress)
                }
            },
            wv.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.notify(.navigation) }
            },
            wv.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.notify(.navigation) }
            },
            wv.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.notify(.url) }
            },
        ]
        audioKVO = StringKVO(wv, "_isPlayingAudio") { [weak self] in
            DispatchQueue.main.async { self?.audioStateChanged() }
        }
    }

    func tearDown() {
        observations.forEach { $0.invalidate() }
        observations = []
        audioKVO?.invalidate()
        audioKVO = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.tab = nil
        webView.removeFromSuperview()
        // Release media/capture right away.
        webView.closeAllMediaPresentations { }
        webView.pauseAllMediaPlayback { }
        webView.loadHTMLString("", baseURL: nil)
    }

    private func notify(_ change: TabChange) {
        guard let controller else { return }
        controller.tabChanged(self, change)
        ExtensionManager.shared.tabChanged(self, change, in: controller)
    }

    // MARK: Display

    var url: URL? { webView.url ?? pendingRestore?.url }

    /// The page this tab was opened with as its New Tab page (nil if it was opened for a URL).
    var ntpURL: URL?

    var isNewTabPage: Bool {
        guard let u = url else { return pendingRestore == nil }
        if u.isInternal && u.host == "newtab" { return true }
        guard webView.backForwardList.backItem == nil else { return false }
        if u.absoluteString == "about:blank" { return true }
        guard let ntp = ntpURL else { return false }
        // Search-engine home pages often add tracking query parameters (e.g. google.com/?zx=…).
        return u.host == ntp.host && (u.path.isEmpty ? "/" : u.path) == (ntp.path.isEmpty ? "/" : ntp.path) && u.fragment == nil
    }

    var title: String {
        if isNewTabPage { return "New Tab" }
        if let t = pendingRestore?.title, !t.isEmpty, webView.url == nil { return t }
        if let t = webView.title, !t.trimmed.isEmpty { return t }
        if isNewTabPage { return "New Tab" }
        if let u = url {
            if u.isInternal { return InternalScheme.title(for: u) }
            return u.chromeDisplayString()
        }
        return isLoading ? "Loading…" : "New Tab"
    }

    var security: SecurityLevel {
        guard let u = webView.url else { return .none }
        if u.isInternal { return .internalPage }
        if u.scheme == "webkit-extension" { return .extensionPage }
        if u.scheme == "file" { return .file }
        if u.scheme == "https" {
            if let h = u.host, Tab.certExceptions.contains(h) { return .certError }
            return .secure
        }
        if u.scheme == "http" { return .insecure }
        return .none
    }

    var zoom: Double { Double(webView.pageZoom) }

    private func titleChanged() {
        if let u = webView.url, let t = webView.title, !t.isEmpty, !isPrivate, !showingErrorPage, !isNewTabPage {
            HistoryStore.shared.updateTitle(url: u, title: t)
        }
        notify(.title)
    }

    private func urlChanged() {
        if let u = webView.url { pendingRestore = nil; _ = u }
        updateFavicon()
        notify([.url, .title])
    }

    func updateFavicon() {
        let newIcon: NSImage?
        if let u = webView.url ?? pendingRestore?.url {
            newIcon = u.isInternal ? nil : FaviconStore.shared.image(for: u)
        } else {
            newIcon = nil
        }
        if newIcon !== favicon {
            favicon = newIcon
            notify(.favicon)
        }
    }

    func faviconsChanged(host: String?) {
        guard let h = url?.host?.lowercased(), host == nil || host == h else { return }
        updateFavicon()
    }

    // MARK: Loading

    /// - Parameter httpFallback: the URL was typed without a scheme and upgraded to https;
    ///   fall back to http if the secure connection fails (Chrome's HTTPS-Upgrades behavior).
    func load(_ url: URL, typed: Bool = false, httpFallback: Bool = false) {
        pendingRestore = nil
        showingErrorPage = false
        typedNavigationURL = typed ? url : nil
        httpsFallback = nil
        if httpFallback, url.scheme == "https", var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.scheme = "http"
            httpsFallback = comps.url
        }
        if url.scheme == "file" {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else if url.scheme == "javascript" {
            let js = url.absoluteString.dropFirst("javascript:".count).removingPercentEncoding ?? ""
            webView.evaluateJavaScript(String(js)) { _, _ in }
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    /// Loads deferred session state the first time the tab is shown.
    func ensureLoaded() {
        guard let p = pendingRestore, webView.url == nil else { return }
        if let state = p.interactionState {
            webView.interactionState = state
            if webView.url == nil { webView.load(URLRequest(url: p.url)) }
        } else {
            load(p.url)
        }
        pendingRestore = nil
    }

    func reload(fromOrigin: Bool = false) {
        if pendingRestore != nil { ensureLoaded(); return }
        if showingErrorPage, let u = webView.url { load(u); return }
        if webView.url == nil, let u = url { load(u); return }
        fromOrigin ? webView.reloadFromOrigin() : webView.reload()
    }

    func setMuted(_ muted: Bool) {
        let sel = NSSelectorFromString("_setPageMuted:")
        guard webView.responds(to: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt) -> Void
        let imp = webView.method(for: sel)
        unsafeBitCast(imp, to: Fn.self)(webView, sel, muted ? 1 : 0)
        isMuted = muted
        notify(.audio)
    }

    private func audioStateChanged() {
        let playing = (webView.value(forKey: "_isPlayingAudio") as? Bool) ?? false
        if playing != isAudible {
            isAudible = playing
            notify(.audio)
        }
    }

    func setZoom(_ z: Double) {
        let clamped = min(5, max(0.25, z))
        webView.pageZoom = CGFloat(clamped)
        if !isPrivate { Settings.shared.setZoom(clamped, forHost: webView.url?.host) }
        notify(.zoom)
    }

    private func applySiteZoom() {
        let z = Settings.shared.zoom(forHost: webView.url?.host)
        if abs(Double(webView.pageZoom) - z) > 0.001 {
            webView.pageZoom = CGFloat(z)
            notify(.zoom)
        }
    }

    // MARK: Page messages

    func hoveredLinkChanged(_ href: String) {
        hoveredLink = href
        controller?.hoveredLinkChanged(self)
    }

    func receivedFaviconLinks(_ body: [String: Any]) {
        guard let page = (body["page"] as? String).flatMap(URL.init(string:)), page.isWebURL else { return }
        let links = body["links"] as? [[String: Any]] ?? []
        var scored: [(Int, URL)] = []
        for l in links {
            guard let href = (l["href"] as? String).flatMap(URL.init(string:)) else { continue }
            let rel = (l["rel"] as? String ?? "").lowercased()
            let sizes = l["sizes"] as? String ?? ""
            var score = rel.contains("apple-touch") ? 2 : 5
            if let n = Int(sizes.lowercased().split(separator: "x").first ?? "") { score = (n >= 32 && n <= 64) ? 9 : (n > 64 ? 6 : 4) }
            if href.pathExtension.lowercased() == "svg" || (l["type"] as? String) == "image/svg+xml" { score = 7 }
            scored.append((score, href))
        }
        let candidates = scored.sorted { $0.0 > $1.0 }.map(\.1)
        let hadIcon = FaviconStore.shared.image(for: page) != nil
        // Refresh at most once per page load unless we have nothing.
        if hadIcon && candidates.isEmpty { return }
        FaviconStore.shared.fetch(candidates: candidates, for: page)
    }

    // MARK: Dialog queue (JS dialogs wait until the tab is active, like Chrome)

    func runWhenActive(_ block: @escaping () -> Void) {
        if controller?.activeTab === self, controller?.window?.isVisible == true {
            block()
        } else {
            pendingDialogs.append(block)
        }
    }

    func didBecomeActive() {
        lastActivated = Date()
        ensureLoaded()
        let queued = pendingDialogs
        pendingDialogs = []
        queued.forEach { $0() }
    }

    // MARK: Error pages

    private func showError(_ error: NSError, url: URL) {
        showingErrorPage = true
        let html = ErrorPages.networkError(error, url: url)
        webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
    }

    private func showCertificateError(_ error: NSError, url: URL) {
        showingErrorPage = true
        let token = UUID().uuidString
        Tab.proceedTokens[token] = url
        let html = ErrorPages.certificateError(error, url: url, proceedURL: InternalScheme.url("proceed?token=\(token)"))
        webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
    }

    fileprivate func handleProceed(_ url: URL) -> Bool {
        guard url.isInternal, url.host == "proceed",
              let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "token" })?.value,
              let target = Tab.proceedTokens.removeValue(forKey: token), let host = target.host else { return false }
        Tab.certExceptions.insert(host)
        load(target)
        return true
    }
}

// MARK: - WKNavigationDelegate

extension Tab: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel, preferences); return }

        if url.isInternal, url.host == "proceed" {
            _ = handleProceed(url)
            decisionHandler(.cancel, preferences)
            return
        }

        if action.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }

        let scheme = url.scheme?.lowercased() ?? ""
        let webSchemes: Set<String> = ["http", "https", "file", "about", "data", "blob", InternalScheme.name, "webkit-extension", "javascript"]
        if !webSchemes.contains(scheme) {
            decisionHandler(.cancel, preferences)
            if action.targetFrame?.isMainFrame ?? true {
                controller?.openExternal(url, from: self, userInitiated: action.navigationType == .linkActivated)
            }
            return
        }

        // Link clicks with modifiers: ⌘ / middle → new tab, ⇧ → new window, ⌥ → download.
        if action.navigationType == .linkActivated, action.targetFrame?.isMainFrame ?? false || action.targetFrame == nil {
            let flags = action.modifierFlags
            let middle = action.buttonNumber == 4
            if flags.contains(.option) && !flags.contains(.command) {
                decisionHandler(.download, preferences)
                return
            }
            if flags.contains(.command) || middle {
                controller?.openInNewTab(url, from: self, foreground: flags.contains(.shift))
                decisionHandler(.cancel, preferences)
                return
            }
            if flags.contains(.shift) {
                controller?.openInNewWindow(url, isPrivate: isPrivate)
                decisionHandler(.cancel, preferences)
                return
            }
        }

        if action.targetFrame?.isMainFrame == true {
            showingErrorPage = false
            if typedNavigationURL != url && action.navigationType != .other { typedNavigationURL = nil }
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if let http = response.response as? HTTPURLResponse,
           let disp = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(), disp.hasPrefix("attachment") {
            decisionHandler(.download)
            return
        }
        if !response.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        DownloadManager.shared.track(download, from: self)
        closeIfOnlyUsedForDownload()
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        DownloadManager.shared.track(download, from: self)
        closeIfOnlyUsedForDownload()
    }

    /// A tab opened just to fetch a file (link with target=_blank, external URL) closes itself, like Chrome.
    private func closeIfOnlyUsedForDownload() {
        guard webView.url == nil, !hasCommitted, ntpURL == nil, let c = controller, c.tabs.count > 1 else { return }
        DispatchQueue.main.async { [weak self, weak c] in
            guard let self, let c, self.webView.url == nil else { return }
            c.closeTab(self)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        controller?.tabStartedNavigation(self)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        hasCommitted = true
        omniboxEditText = nil
        applySiteZoom()
        if let u = webView.url, !isPrivate, !showingErrorPage, !isNewTabPage {
            let typed = typedNavigationURL.map { $0.host == u.host } ?? false
            HistoryStore.shared.addVisit(url: u, title: webView.title, typed: typed)
            lastRecordedURL = u
        }
        typedNavigationURL = nil
        updateFavicon()
        controller?.tabCommitted(self)
        notify([.url, .navigation])
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        httpsFallback = nil
        notify([.loading, .title])
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleFailure(error as NSError)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        if e.code == NSURLErrorCancelled { return }
        notify(.loading)
    }

    private func handleFailure(_ e: NSError) {
        notify(.loading)
        if e.code == NSURLErrorCancelled && e.domain == NSURLErrorDomain { return }
        // WebKit "frame load interrupted" (downloads, policy changes) and plug-in handled.
        if e.domain == "WebKitErrorDomain" && (e.code == 102 || e.code == 204) { return }
        let failing = (e.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url
        guard let url = failing else { return }

        // HTTPS-first fallback for typed hosts.
        if let fb = httpsFallback, url.scheme == "https", url.host == fb.host,
           [NSURLErrorCannotConnectToHost, NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
            NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
            NSURLErrorClientCertificateRejected, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, -1200].contains(e.code) {
            httpsFallback = nil
            webView.load(URLRequest(url: fb))
            return
        }
        httpsFallback = nil

        if e.domain == NSURLErrorDomain && [NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
                                            NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
                                            NSURLErrorSecureConnectionFailed, -1200].contains(e.code) {
            showCertificateError(e, url: url)
            return
        }
        if e.domain == "WebKitErrorDomain" && e.code == 101 {
            // Can't show URL (unsupported scheme) – hand off.
            controller?.openExternal(url, from: self, userInitiated: true)
            return
        }
        if url.scheme == "file" {
            showError(e, url: url)
            return
        }
        showError(e, url: url)
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            if Tab.certExceptions.contains(space.host), let trust = space.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
            return
        }
        if [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM].contains(space.authenticationMethod) {
            if challenge.previousFailureCount > 2 { completionHandler(.cancelAuthenticationChallenge, nil); return }
            runWhenActive { [weak self] in
                guard let self, let controller = self.controller else { completionHandler(.cancelAuthenticationChallenge, nil); return }
                Dialogs.authenticate(host: space.host, realm: space.realm, window: controller.window) { cred in
                    if let cred { completionHandler(.useCredential, cred) } else { completionHandler(.cancelAuthenticationChallenge, nil) }
                }
            }
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        NSLog("Chromari: web content process terminated for %@", webView.url?.absoluteString ?? "-")
        isLoading = false
        notify(.loading)
        if controller?.activeTab === self, let u = webView.url {
            showingErrorPage = true
            webView.loadSimulatedRequest(URLRequest(url: u), responseHTML: ErrorPages.crashed(url: u))
        }
    }
}

// MARK: - WKUIDelegate

extension Tab: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let controller else { return nil }
        let disposition = self.webView.pendingContextDisposition
        self.webView.pendingContextDisposition = nil
        if disposition == .incognito, let url = action.request.url {
            controller.openInNewWindow(url, isPrivate: true)
            return nil
        }
        let newView = BrowserWebView(frame: webView.bounds, configuration: configuration)
        let tab = Tab(webView: newView, isPrivate: isPrivate)
        tab.opener = self
        let isPopup = windowFeatures.width != nil || windowFeatures.height != nil || windowFeatures.toolbarsVisibility?.boolValue == false
        switch disposition {
        case .newTab:
            controller.insertTab(tab, after: self, activate: false)
        case .newWindow:
            controller.openTabInNewWindow(tab)
        default:
            if isPopup && disposition == nil {
                controller.openPopup(tab, features: windowFeatures)
            } else {
                let background = action.modifierFlags.contains(.command) || action.buttonNumber == 4
                controller.insertTab(tab, after: self, activate: !background)
            }
        }
        return newView
    }

    func webViewDidClose(_ webView: WKWebView) {
        controller?.closeTab(self)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor () -> Void) {
        runWhenActive { [weak self] in
            guard let self, let w = self.controller?.window else { completionHandler(); return }
            Dialogs.jsAlert(message: message, origin: frame.securityOrigin, window: w) { completionHandler() }
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (Bool) -> Void) {
        runWhenActive { [weak self] in
            guard let self, let w = self.controller?.window else { completionHandler(false); return }
            Dialogs.jsConfirm(message: message, origin: frame.securityOrigin, window: w, completion: completionHandler)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        runWhenActive { [weak self] in
            guard let self, let w = self.controller?.window else { completionHandler(nil); return }
            Dialogs.jsPrompt(message: prompt, defaultText: defaultText, origin: frame.securityOrigin, window: w, completion: completionHandler)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.resolvesAliases = true
        if let w = controller?.window {
            panel.beginSheetModal(for: w) { r in completionHandler(r == .OK ? panel.urls : nil) }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let originKey = "\(origin.protocol)://\(origin.host)\(origin.port > 0 ? ":\(origin.port)" : "")"
        let kind: String
        switch type {
        case .camera: kind = "camera"
        case .microphone: kind = "microphone"
        default: kind = "camera+microphone"
        }
        if let saved = Settings.shared.permission(originKey, kind) {
            decisionHandler(saved == "allow" ? .grant : .deny)
            return
        }
        runWhenActive { [weak self] in
            guard let self, let w = self.controller?.window else { decisionHandler(.deny); return }
            Dialogs.permission(origin: origin.host, kind: kind, window: w) { allow, remember in
                if remember && !self.isPrivate { Settings.shared.setPermission(originKey, kind, allow ? "allow" : "block") }
                decisionHandler(allow ? .grant : .deny)
            }
        }
    }
}

// MARK: - Error page HTML

enum ErrorPages {
    private static func page(title: String, icon: String, heading: String, body: String, details: String, buttons: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
        <title>\(title.htmlEscaped)</title>
        <style>
        :root { color-scheme: light dark; }
        body { font: 15px -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; color: #1f1f1f; background: #fff; margin: 0; }
        @media (prefers-color-scheme: dark) { body { color: #e3e3e3; background: #202124; } .details { color: #9aa0a6 !important; } }
        .wrap { max-width: 600px; margin: 14vh auto 0; padding: 0 24px; }
        .icon { width: 72px; height: 72px; margin-bottom: 28px; }
        h1 { font-size: 24px; font-weight: 500; margin: 0 0 16px; line-height: 1.25; }
        p { line-height: 1.6; margin: 0 0 12px; color: inherit; }
        .details { color: #5e5e5e; font-size: 13px; margin-top: 18px; }
        .buttons { margin-top: 40px; display: flex; gap: 12px; justify-content: flex-end; }
        button, a.btn { font: 500 14px -apple-system, sans-serif; border-radius: 20px; padding: 10px 24px; border: 1px solid #c4c7c5; background: transparent; color: #0b57d0; cursor: pointer; text-decoration: none; }
        button.primary { background: #0b57d0; color: #fff; border-color: #0b57d0; }
        .danger { color: #b3261e; }
        ul { padding-left: 20px; line-height: 1.7; }
        code { font: 13px ui-monospace, Menlo, monospace; }
        </style></head><body><div class="wrap">
        \(icon)
        <h1>\(heading)</h1>
        \(body)
        <div class="details">\(details)</div>
        <div class="buttons">\(buttons)</div>
        </div></body></html>
        """
    }

    static let pageIcon = """
    <svg class="icon" viewBox="0 0 72 72"><rect x="10" y="6" width="52" height="60" rx="6" fill="none" stroke="#9aa0a6" stroke-width="4"/>
    <path d="M24 30l8 8m0-8l-8 8M40 30l8 8m0-8l-8 8M26 52c6-5 14-5 20 0" stroke="#9aa0a6" stroke-width="4" fill="none" stroke-linecap="round"/></svg>
    """

    static let warnIcon = """
    <svg class="icon" viewBox="0 0 72 72"><path d="M36 6L64 18v18c0 16-12 27-28 30C20 63 8 52 8 36V18z" fill="#d93025"/>
    <path d="M36 22v18" stroke="#fff" stroke-width="6" stroke-linecap="round"/><circle cx="36" cy="50" r="4" fill="#fff"/></svg>
    """

    static func networkError(_ e: NSError, url: URL) -> String {
        let host = (url.host ?? url.absoluteString).htmlEscaped
        var heading = "This site can’t be reached"
        var body = "<p><b>\(host)</b> unexpectedly closed the connection.</p>"
        var code = "ERR_FAILED"
        switch e.code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            body = "<p>Check if there is a typo in <b>\(host)</b>.</p><ul><li>Checking the connection</li><li>Checking the proxy, firewall, and DNS configuration</li></ul>"
            code = "DNS_PROBE_FINISHED_NXDOMAIN"
        case NSURLErrorNotConnectedToInternet:
            heading = "No internet"
            body = "<p>Try:</p><ul><li>Checking the network cables, modem, and router</li><li>Reconnecting to Wi-Fi</li></ul>"
            code = "ERR_INTERNET_DISCONNECTED"
        case NSURLErrorTimedOut:
            body = "<p><b>\(host)</b> took too long to respond.</p><ul><li>Checking the connection</li><li>Checking the proxy and the firewall</li></ul>"
            code = "ERR_TIMED_OUT"
        case NSURLErrorCannotConnectToHost:
            body = "<p><b>\(host)</b> refused to connect.</p><ul><li>Checking the connection</li><li>Checking the proxy and the firewall</li></ul>"
            code = "ERR_CONNECTION_REFUSED"
        case NSURLErrorNetworkConnectionLost:
            body = "<p>The connection to <b>\(host)</b> was interrupted.</p>"
            code = "ERR_NETWORK_CHANGED"
        case NSURLErrorFileDoesNotExist:
            heading = "Your file couldn’t be accessed"
            body = "<p>It may have been moved, edited, or deleted.</p>"
            code = "ERR_FILE_NOT_FOUND"
        case NSURLErrorBadURL, NSURLErrorUnsupportedURL:
            heading = "This address can’t be opened"
            body = "<p>The web address <code>\(url.absoluteString.htmlEscaped)</code> is not valid.</p>"
            code = "ERR_INVALID_URL"
        case NSURLErrorHTTPTooManyRedirects:
            heading = "This page isn’t working"
            body = "<p><b>\(host)</b> redirected you too many times.</p><ul><li>Try deleting your cookies.</li></ul>"
            code = "ERR_TOO_MANY_REDIRECTS"
        default:
            if e.domain == "WebKitErrorDomain" {
                heading = "This page isn’t working"
                body = "<p>\(e.localizedDescription.htmlEscaped)</p>"
                code = "WEBKIT_ERROR_\(e.code)"
            } else {
                body = "<p>\(e.localizedDescription.htmlEscaped)</p>"
            }
        }
        return page(title: url.host ?? "Error", icon: pageIcon, heading: heading, body: body, details: code,
                    buttons: "<button class=\"primary\" onclick=\"location.reload()\">Reload</button>")
    }

    static func certificateError(_ e: NSError, url: URL, proceedURL: URL) -> String {
        let host = (url.host ?? "").htmlEscaped
        let body = """
        <p>Attackers might be trying to steal your information from <b>\(host)</b> (for example, passwords, messages, or credit cards).</p>
        <details><summary style="cursor:pointer;color:#0b57d0;margin:18px 0 10px">Advanced</summary>
        <p>This server could not prove that it is <b>\(host)</b>; its security certificate is not trusted by your computer’s operating system.
        This may be caused by a misconfiguration or an attacker intercepting your connection.</p>
        <p><a class="danger" href="\(proceedURL.absoluteString)">Proceed to \(host) (unsafe)</a></p></details>
        """
        return page(title: "Privacy error", icon: warnIcon, heading: "Your connection is not private", body: body,
                    details: "NET::ERR_CERT_INVALID — \(e.localizedDescription.htmlEscaped)",
                    buttons: "<button class=\"primary\" onclick=\"history.length > 1 ? history.back() : (location.href='about:blank')\">Back to safety</button>")
    }

    static func crashed(url: URL) -> String {
        page(title: "Page crashed", icon: pageIcon, heading: "This page crashed",
             body: "<p>Something went wrong while displaying this webpage.</p>", details: "RESULT_CODE_WEBCONTENT_TERMINATED",
             buttons: "<button class=\"primary\" onclick=\"location.reload()\">Reload</button>")
    }
}
