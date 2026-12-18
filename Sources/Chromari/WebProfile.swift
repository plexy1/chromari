import WebKit

/// Builds WKWebViewConfigurations for normal and incognito browsing.
@MainActor
final class WebProfile: NSObject {
    static let normal = WebProfile(isPrivate: false)
    private static var incognitoSession: WebProfile?

    /// All incognito windows share one ephemeral session until the last one closes (like Chrome).
    static var incognito: WebProfile {
        if let p = incognitoSession { return p }
        let p = WebProfile(isPrivate: true)
        incognitoSession = p
        return p
    }

    static func endIncognitoSessionIfUnused() {
        let anyOpen = BrowserWindowController.all.contains { $0.isPrivate }
        if !anyOpen { incognitoSession = nil }
    }

    let isPrivate: Bool
    let dataStore: WKWebsiteDataStore
    let userContentController = WKUserContentController()
    private var spare: BrowserWebView?

    private init(isPrivate: Bool) {
        self.isPrivate = isPrivate
        self.dataStore = isPrivate ? .nonPersistent() : .default()
        super.init()
        let world = WKContentWorld.defaultClient
        userContentController.addUserScript(WKUserScript(source: Scripts.helpers, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
        userContentController.add(ScriptMessageRouter.shared, contentWorld: world, name: "chromariHover")
        userContentController.add(ScriptMessageRouter.shared, contentWorld: world, name: "chromariFavicon")
        userContentController.addScriptMessageHandler(InternalBridge.shared, contentWorld: .page, name: "chromari")
    }

    func makeConfiguration() -> WKWebViewConfiguration {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = dataStore
        c.userContentController = userContentController
        c.applicationNameForUserAgent = UserAgent.applicationName
        c.setURLSchemeHandler(InternalSchemeHandler.shared, forURLScheme: InternalScheme.name)
        c.allowsAirPlayForMediaPlayback = true
        c.mediaTypesRequiringUserActionForPlayback = Settings.shared.autoplay ? [] : .audio
        c.suppressesIncrementalRendering = false
        c.upgradeKnownHostsToHTTPS = Settings.shared.httpsUpgrade
        let prefs = c.preferences
        prefs.isElementFullscreenEnabled = true
        prefs.javaScriptCanOpenWindowsAutomatically = !Settings.shared.blockPopups
        prefs.isFraudulentWebsiteWarningEnabled = Settings.shared.safeBrowsing
        prefs.isTextInteractionEnabled = true
        prefs.isSiteSpecificQuirksModeEnabled = true
        prefs.setValue(true, forKey: "developerExtrasEnabled")
        c.defaultWebpagePreferences.preferredContentMode = .desktop
        c.defaultWebpagePreferences.allowsContentJavaScript = true
        if let controller = ExtensionManager.shared.controller {
            c.webExtensionController = controller
        }
        return c
    }

    func makeWebView() -> BrowserWebView {
        if let s = spare {
            spare = nil
            scheduleSpare()
            return s
        }
        let wv = BrowserWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), configuration: makeConfiguration())
        scheduleSpare()
        return wv
    }

    /// Keeps one pre-created web view around so opening a tab is instant.
    private func scheduleSpare() {
        guard spare == nil else { return }
        scheduleTimer(1.0) { [weak self] in
            guard let self, self.spare == nil else { return }
            self.spare = BrowserWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), configuration: self.makeConfiguration())
        }
    }

    /// Called when settings that affect configurations change.
    func dropSpare() { spare = nil }
}

/// Routes isolated-world messages (link hover, favicons) to the owning tab.
@MainActor
final class ScriptMessageRouter: NSObject, WKScriptMessageHandler {
    static let shared = ScriptMessageRouter()

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let wv = message.webView as? BrowserWebView, let tab = wv.tab else { return }
        switch message.name {
        case "chromariHover":
            tab.hoveredLinkChanged(message.body as? String ?? "")
        case "chromariFavicon":
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            tab.receivedFaviconLinks(body)
        default: break
        }
    }
}

enum Scripts {
    /// Injected into every frame in the isolated client world.
    static let helpers = #"""
    (() => {
      if (window.__chromariHelpers) return;
      window.__chromariHelpers = true;
      const post = (name, msg) => { try { window.webkit.messageHandlers[name].postMessage(msg); } catch (e) {} };

      // Status bubble: report hovered link URLs.
      let last = null;
      const linkOf = (t) => (t && t.closest) ? t.closest('a[href], area[href]') : null;
      document.addEventListener('mouseover', (e) => {
        const a = linkOf(e.target);
        const href = a ? String(a.href || '') : '';
        if (href !== last) { last = href; post('chromariHover', href); }
      }, true);
      document.addEventListener('mouseout', (e) => {
        if (!e.relatedTarget && last) { last = ''; post('chromariHover', ''); }
      }, true);

      if (window.top !== window) return;

      // Favicons.
      let timer = null;
      const report = () => {
        const links = Array.from(document.querySelectorAll('link[rel]'))
          .filter(l => /(^|\s)(icon|shortcut icon|apple-touch-icon|apple-touch-icon-precomposed)(\s|$)/i.test(l.rel) && l.href)
          .map(l => ({ href: l.href, rel: l.rel, sizes: l.getAttribute('sizes') || '', type: l.type || '' }));
        post('chromariFavicon', { page: location.href, links });
      };
      const schedule = () => { clearTimeout(timer); timer = setTimeout(report, 300); };
      const start = () => {
        report();
        if (document.head) new MutationObserver(schedule).observe(document.head, { childList: true, subtree: true, attributes: true, attributeFilter: ['href', 'rel'] });
      };
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, { once: true }); else start();

      // Find in page (Chrome-style: all matches highlighted, current one orange).
      window.__chromariFind = (() => {
        let ranges = [], cur = -1, sheet = null, styleEl = null;
        const HL = 'chromari-find', HLC = 'chromari-find-current';
        const css = `::highlight(${HL}){background-color:#ffff00;color:#1f1f1f}::highlight(${HLC}){background-color:#ff9632;color:#1f1f1f}`;
        const hasHL = () => !!(window.CSS && CSS.highlights && window.Highlight);
        const ensureStyle = () => {
          try {
            if (!sheet) { sheet = new CSSStyleSheet(); sheet.replaceSync(css); }
            if (!document.adoptedStyleSheets.includes(sheet)) document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
          } catch (e) {
            if (!styleEl || !styleEl.isConnected) {
              styleEl = document.createElement('style'); styleEl.textContent = css;
              (document.head || document.documentElement).appendChild(styleEl);
            }
          }
        };
        const clear = () => {
          ranges = []; cur = -1;
          if (hasHL()) { CSS.highlights.delete(HL); CSS.highlights.delete(HLC); }
          try { if (sheet) document.adoptedStyleSheets = document.adoptedStyleSheets.filter(s => s !== sheet); } catch (e) {}
          if (styleEl) { styleEl.remove(); styleEl = null; }
        };
        const visCache = new WeakMap();
        const visible = (el) => {
          if (visCache.has(el)) return visCache.get(el);
          let v = true;
          if (el.checkVisibility) v = el.checkVisibility({ checkVisibilityCSS: true, visibilityProperty: true });
          else { const s = getComputedStyle(el); v = s.display !== 'none' && s.visibility !== 'hidden'; }
          visCache.set(el, v);
          return v;
        };
        const focusCurrent = () => {
          const r = ranges[cur];
          if (!r) return;
          if (hasHL()) CSS.highlights.set(HLC, new Highlight(r));
          const rect = r.getBoundingClientRect();
          if (rect.top < 60 || rect.bottom > innerHeight - 20 || rect.left < 0 || rect.right > innerWidth) {
            const el = r.startContainer.parentElement;
            if (el) el.scrollIntoView({ block: 'center', inline: 'nearest' });
          }
        };
        const search = (q) => {
          clear();
          if (!q) return { count: 0, index: 0 };
          const root = document.body || document.documentElement;
          const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
            acceptNode(n) {
              const p = n.parentElement;
              if (!p || !n.nodeValue) return NodeFilter.FILTER_REJECT;
              const t = p.tagName;
              if (t === 'SCRIPT' || t === 'STYLE' || t === 'NOSCRIPT' || t === 'TEMPLATE') return NodeFilter.FILTER_REJECT;
              return visible(p) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT;
            }
          });
          const nodes = [], starts = [];
          let text = '';
          while (walker.nextNode()) { const n = walker.currentNode; starts.push(text.length); nodes.push(n); text += n.nodeValue; }
          const hay = text.toLowerCase(), needle = q.toLowerCase();
          if (hay.length !== text.length) return { count: 0, index: 0 };
          const locate = (pos) => {
            let lo = 0, hi = starts.length - 1;
            while (lo < hi) { const mid = (lo + hi + 1) >> 1; if (starts[mid] <= pos) lo = mid; else hi = mid - 1; }
            return [nodes[lo], pos - starts[lo]];
          };
          let i = 0;
          while ((i = hay.indexOf(needle, i)) !== -1 && ranges.length < 10000) {
            const [sn, so] = locate(i);
            const [en, eo] = locate(i + needle.length - 1);
            try { const r = document.createRange(); r.setStart(sn, so); r.setEnd(en, eo + 1); ranges.push(r); } catch (e) {}
            i += needle.length;
          }
          if (!ranges.length) return { count: 0, index: 0 };
          if (hasHL()) { ensureStyle(); CSS.highlights.set(HL, new Highlight(...ranges)); }
          cur = 0;
          for (let k = 0; k < ranges.length; k++) { if (ranges[k].getBoundingClientRect().bottom >= 0) { cur = k; break; } }
          focusCurrent();
          return { count: ranges.length, index: cur + 1 };
        };
        const step = (d) => {
          if (!ranges.length) return { count: 0, index: 0 };
          cur = (cur + d + ranges.length) % ranges.length;
          focusCurrent();
          return { count: ranges.length, index: cur + 1 };
        };
        const finish = () => {
          const r = ranges[cur];
          clear();
          if (r) { const s = getSelection(); s.removeAllRanges(); s.addRange(r); }
        };
        return { search, next: () => step(1), prev: () => step(-1), clear, finish };
      })();
    })();
    """#
}
