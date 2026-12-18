import WebKit

enum LinkDisposition { case newTab, newWindow, incognito }

/// WKWebView with Chrome-style context menus.
@MainActor
final class BrowserWebView: WKWebView {
    weak var tab: Tab?
    /// Set by a context-menu item just before WebKit asks us to create a new web view.
    var pendingContextDisposition: LinkDisposition?
    private var forwardedItems: [NSMenuItem] = []
    /// When set, the next download triggered from a context menu asks where to save.
    var nextDownloadAsks = false

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        forwardedItems = []
        let id = { (item: NSMenuItem) -> String in item.identifier?.rawValue ?? "" }
        var items = menu.items
        var result: [NSMenuItem] = []
        let isPrivate = tab?.isPrivate ?? false

        func forward(_ original: NSMenuItem, title: String, disposition: LinkDisposition?, asks: Bool = false) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(forwardedAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ForwardedMenuAction(original: original, disposition: disposition, asks: asks)
            forwardedItems.append(item)
            return item
        }

        let hasLink = items.contains { id($0) == "WKMenuItemIdentifierOpenLinkInNewWindow" }
        while !items.isEmpty {
            let item = items.removeFirst()
            switch id(item) {
            case "WKMenuItemIdentifierOpenLinkInNewWindow":
                result.append(forward(item, title: "Open Link in New Tab", disposition: .newTab))
                result.append(forward(item, title: "Open Link in New Window", disposition: .newWindow))
                if !isPrivate { result.append(forward(item, title: "Open Link in Incognito Window", disposition: .incognito)) }
                result.append(.separator())
            case "WKMenuItemIdentifierDownloadLinkedFile":
                result.append(forward(item, title: "Save Link As…", disposition: nil, asks: true))
            case "WKMenuItemIdentifierCopyLink":
                item.title = "Copy Link Address"
                result.append(item)
            case "WKMenuItemIdentifierOpenImageInNewWindow":
                result.append(forward(item, title: "Open Image in New Tab", disposition: .newTab))
            case "WKMenuItemIdentifierDownloadImage":
                result.append(forward(item, title: "Save Image As…", disposition: nil, asks: true))
            case "WKMenuItemIdentifierCopyImage":
                item.title = "Copy Image"
                result.append(item)
            case "WKMenuItemIdentifierOpenMediaInNewWindow":
                result.append(forward(item, title: "Open Video in New Tab", disposition: .newTab))
            case "WKMenuItemIdentifierDownloadMedia":
                result.append(forward(item, title: "Save Video As…", disposition: nil, asks: true))
            case "WKMenuItemIdentifierSearchWeb":
                let selection = item.title
                let engine = Settings.shared.searchEngine.name
                let search = NSMenuItem(title: "Search \(engine) for “\(Self.selectionPreview(from: selection))”", action: #selector(searchSelection(_:)), keyEquivalent: "")
                search.target = self
                search.representedObject = item
                forwardedItems.append(search)
                result.append(search)
            case "WKMenuItemIdentifierInspectElement":
                item.title = "Inspect"
                result.append(item)
            case "WKMenuItemIdentifierReload":
                result.append(item)
                if !hasLink {
                    result.append(.separator())
                    result.append(own("Save As…", #selector(BrowserWindowController.savePageAs(_:))))
                    result.append(own("Print…", #selector(BrowserWindowController.printPage(_:))))
                    result.append(.separator())
                    result.append(own("View Page Source", #selector(BrowserWindowController.viewSource(_:))))
                }
            default:
                result.append(item)
            }
        }

        // Extension context-menu items (menus API).
        if let tab {
            let extItems = ExtensionManager.shared.contextMenuItems(for: tab)
            if !extItems.isEmpty {
                result.append(.separator())
                result.append(contentsOf: extItems)
            }
        }

        // Tidy separators.
        var cleaned: [NSMenuItem] = []
        for item in result {
            if item.isSeparatorItem && (cleaned.isEmpty || cleaned.last!.isSeparatorItem) { continue }
            cleaned.append(item)
        }
        while cleaned.last?.isSeparatorItem == true { cleaned.removeLast() }
        menu.removeAllItems()
        cleaned.forEach { menu.addItem($0) }
    }

    private func own(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = tab?.controller
        return item
    }

    private static func selectionPreview(from title: String) -> String {
        // WebKit's title is "Search with Google" style; we read the selection via the pasteboard-free path below.
        let s = title
        if let open = s.firstIndex(of: "“"), let close = s.lastIndex(of: "”"), open < close {
            return String(s[s.index(after: open)..<close])
        }
        return "selection"
    }

    @objc private func forwardedAction(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? ForwardedMenuAction else { return }
        pendingContextDisposition = info.disposition
        nextDownloadAsks = info.asks
        if let action = info.original.action {
            NSApp.sendAction(action, to: info.original.target, from: info.original)
        }
        // If WebKit didn't create a web view synchronously, don't leak the disposition into later popups.
        DispatchQueue.main.async { [weak self] in self?.pendingContextDisposition = nil }
    }

    @objc private func searchSelection(_ sender: NSMenuItem) {
        evaluateJavaScript("window.getSelection().toString()") { [weak self] result, _ in
            guard let self, let text = (result as? String)?.trimmed, !text.isEmpty else { return }
            let url = Settings.shared.searchEngine.searchURL(text)
            self.tab?.controller?.openInNewTab(url, from: self.tab, foreground: true)
        }
    }

    // Selection preview for the menu title is filled in asynchronously.
    override func menu(for event: NSEvent) -> NSMenu? {
        super.menu(for: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ExtensionManager.shared.performCommand(for: event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

private final class ForwardedMenuAction {
    let original: NSMenuItem
    let disposition: LinkDisposition?
    let asks: Bool
    init(original: NSMenuItem, disposition: LinkDisposition?, asks: Bool) {
        self.original = original
        self.disposition = disposition
        self.asks = asks
    }
}
