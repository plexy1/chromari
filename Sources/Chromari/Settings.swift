import AppKit

extension Notification.Name {
    static let settingsChanged = Notification.Name("ChromariSettingsChanged")
    static let bookmarksChanged = Notification.Name("ChromariBookmarksChanged")
    static let downloadsChanged = Notification.Name("ChromariDownloadsChanged")
    static let extensionsChanged = Notification.Name("ChromariExtensionsChanged")
    static let faviconsChanged = Notification.Name("ChromariFaviconsChanged")
    static let historyChanged = Notification.Name("ChromariHistoryChanged")
}

struct SearchEngine {
    let id: String
    let name: String
    let keyword: String
    let search: String      // {q}
    let suggest: String?    // {q}; responds with OpenSearch JSON ["q", ["s1", ...]]
    let home: String
    let supportsAIMode: Bool

    func searchURL(_ q: String) -> URL {
        let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? q
        return URL(string: search.replacingOccurrences(of: "{q}", with: enc))!
    }

    func aiModeURL(_ q: String) -> URL {
        let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? q
        return URL(string: "https://www.google.com/search?udm=50&q=\(enc)")!
    }

    /// If `url` is a results page of this engine, returns the query (used to show the
    /// search terms in the omnibox like Chrome's "query in omnibox").
    func query(in url: URL) -> String? {
        guard let t = URL(string: search.replacingOccurrences(of: "{q}", with: "x")),
              url.host == t.host, url.path == t.path,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let key = URLComponents(url: t, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.value == "x" })?.name ?? "q"
        return comps.queryItems?.first(where: { $0.name == key })?.value
    }

    static let all: [SearchEngine] = [
        SearchEngine(id: "google", name: "Google", keyword: "google.com",
                     search: "https://www.google.com/search?q={q}&ie=UTF-8",
                     suggest: "https://suggestqueries.google.com/complete/search?client=firefox&q={q}",
                     home: "https://www.google.com/", supportsAIMode: true),
        SearchEngine(id: "bing", name: "Bing", keyword: "bing.com",
                     search: "https://www.bing.com/search?q={q}",
                     suggest: "https://api.bing.com/osjson.aspx?query={q}",
                     home: "https://www.bing.com/", supportsAIMode: false),
        SearchEngine(id: "duckduckgo", name: "DuckDuckGo", keyword: "duckduckgo.com",
                     search: "https://duckduckgo.com/?q={q}",
                     suggest: "https://duckduckgo.com/ac/?q={q}&type=list",
                     home: "https://duckduckgo.com/", supportsAIMode: false),
        SearchEngine(id: "brave", name: "Brave Search", keyword: "search.brave.com",
                     search: "https://search.brave.com/search?q={q}",
                     suggest: "https://search.brave.com/api/suggest?q={q}",
                     home: "https://search.brave.com/", supportsAIMode: false),
        SearchEngine(id: "ecosia", name: "Ecosia", keyword: "ecosia.org",
                     search: "https://www.ecosia.org/search?q={q}",
                     suggest: "https://ac.ecosia.org/autocomplete?q={q}&type=list",
                     home: "https://www.ecosia.org/", supportsAIMode: false),
        SearchEngine(id: "yahoo", name: "Yahoo!", keyword: "yahoo.com",
                     search: "https://search.yahoo.com/search?p={q}",
                     suggest: nil, home: "https://www.yahoo.com/", supportsAIMode: false),
    ]

    static func byID(_ id: String) -> SearchEngine { all.first { $0.id == id } ?? all[0] }
}

extension CharacterSet {
    static let urlQueryValueAllowed: CharacterSet = {
        var s = CharacterSet.urlQueryAllowed
        s.remove(charactersIn: "&+=?#")
        return s
    }()
}

/// User preferences, stored in UserDefaults.
@MainActor
final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    private init() {
        d.register(defaults: [
            "searchEngine": "google",
            "newTabPage": "searchHome",       // searchHome | chromari | blank | custom
            "customNewTabURL": "",
            "startup": "continue",            // newTab | continue | pages
            "startupPages": [String](),
            "showBookmarksBar": true,
            "showHomeButton": false,
            "homeURL": "",
            "showAppsShortcut": true,
            "askWhereToSave": false,
            "searchSuggestions": true,
            "safeBrowsing": true,
            "httpsUpgrade": true,
            "theme": "system",
            "defaultZoom": 1.0,
            "profileName": "Person 1",
            "showFullURLs": false,
            "autoplay": true,
            "firstRunDone": false,
            "pinnedExtensions": [String](),
            "warnBeforeQuitting": false,
            "blockPopups": true,
            "smoothScrolling": true,
        ])
    }

    private func changed(_ key: String) {
        NotificationCenter.default.post(name: .settingsChanged, object: nil, userInfo: ["key": key])
    }

    var searchEngine: SearchEngine {
        get { SearchEngine.byID(d.string(forKey: "searchEngine") ?? "google") }
        set { d.set(newValue.id, forKey: "searchEngine"); changed("searchEngine") }
    }

    var newTabPage: String {
        get { d.string(forKey: "newTabPage") ?? "searchHome" }
        set { d.set(newValue, forKey: "newTabPage"); changed("newTabPage") }
    }

    var customNewTabURL: String {
        get { d.string(forKey: "customNewTabURL") ?? "" }
        set { d.set(newValue, forKey: "customNewTabURL"); changed("customNewTabURL") }
    }

    /// The URL loaded into a fresh tab.
    var newTabURL: URL {
        switch newTabPage {
        case "chromari": return InternalScheme.url("newtab")
        case "blank": return URL(string: "about:blank")!
        case "custom":
            if let u = URLFixer.fix(customNewTabURL) { return u }
            return URL(string: searchEngine.home)!
        default: return URL(string: searchEngine.home)!
        }
    }

    var startup: String {
        get { d.string(forKey: "startup") ?? "continue" }
        set { d.set(newValue, forKey: "startup"); changed("startup") }
    }

    var startupPages: [String] {
        get { d.stringArray(forKey: "startupPages") ?? [] }
        set { d.set(newValue, forKey: "startupPages"); changed("startupPages") }
    }

    var showBookmarksBar: Bool {
        get { d.bool(forKey: "showBookmarksBar") }
        set { d.set(newValue, forKey: "showBookmarksBar"); changed("showBookmarksBar") }
    }

    var showHomeButton: Bool {
        get { d.bool(forKey: "showHomeButton") }
        set { d.set(newValue, forKey: "showHomeButton"); changed("showHomeButton") }
    }

    var homeURL: String {
        get { d.string(forKey: "homeURL") ?? "" }
        set { d.set(newValue, forKey: "homeURL"); changed("homeURL") }
    }

    var showAppsShortcut: Bool {
        get { d.bool(forKey: "showAppsShortcut") }
        set { d.set(newValue, forKey: "showAppsShortcut"); changed("showAppsShortcut") }
    }

    var downloadDirectory: URL {
        get {
            if let p = d.string(forKey: "downloadDirectory"), FileManager.default.fileExists(atPath: p) {
                return URL(fileURLWithPath: p, isDirectory: true)
            }
            return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        }
        set { d.set(newValue.path, forKey: "downloadDirectory"); changed("downloadDirectory") }
    }

    var askWhereToSave: Bool {
        get { d.bool(forKey: "askWhereToSave") }
        set { d.set(newValue, forKey: "askWhereToSave"); changed("askWhereToSave") }
    }

    var searchSuggestions: Bool {
        get { d.bool(forKey: "searchSuggestions") }
        set { d.set(newValue, forKey: "searchSuggestions"); changed("searchSuggestions") }
    }

    var safeBrowsing: Bool {
        get { d.bool(forKey: "safeBrowsing") }
        set { d.set(newValue, forKey: "safeBrowsing"); changed("safeBrowsing") }
    }

    var httpsUpgrade: Bool {
        get { d.bool(forKey: "httpsUpgrade") }
        set { d.set(newValue, forKey: "httpsUpgrade"); changed("httpsUpgrade") }
    }

    var theme: String {
        get { d.string(forKey: "theme") ?? "system" }
        set { d.set(newValue, forKey: "theme"); changed("theme") }
    }

    var defaultZoom: Double {
        get { d.double(forKey: "defaultZoom") }
        set { d.set(newValue, forKey: "defaultZoom"); changed("defaultZoom") }
    }

    func zoom(forHost host: String?) -> Double {
        guard let host, let z = (d.dictionary(forKey: "siteZoom") as? [String: Double])?[host] else { return defaultZoom }
        return z
    }

    func setZoom(_ z: Double, forHost host: String?) {
        guard let host, !host.isEmpty else { return }
        var all = (d.dictionary(forKey: "siteZoom") as? [String: Double]) ?? [:]
        if abs(z - defaultZoom) < 0.001 { all.removeValue(forKey: host) } else { all[host] = z }
        d.set(all, forKey: "siteZoom")
    }

    var siteZooms: [String: Double] { (d.dictionary(forKey: "siteZoom") as? [String: Double]) ?? [:] }

    func clearSiteZooms() { d.removeObject(forKey: "siteZoom") }

    var profileName: String {
        get { d.string(forKey: "profileName") ?? "Person 1" }
        set { d.set(newValue, forKey: "profileName"); changed("profileName") }
    }

    var profileImagePath: String? {
        get { d.string(forKey: "profileImagePath") }
        set { d.set(newValue, forKey: "profileImagePath"); changed("profileImagePath") }
    }

    var showFullURLs: Bool {
        get { d.bool(forKey: "showFullURLs") }
        set { d.set(newValue, forKey: "showFullURLs"); changed("showFullURLs") }
    }

    var autoplay: Bool {
        get { d.bool(forKey: "autoplay") }
        set { d.set(newValue, forKey: "autoplay"); changed("autoplay") }
    }

    var firstRunDone: Bool {
        get { d.bool(forKey: "firstRunDone") }
        set { d.set(newValue, forKey: "firstRunDone") }
    }

    var pinnedExtensions: [String] {
        get { d.stringArray(forKey: "pinnedExtensions") ?? [] }
        set { d.set(newValue, forKey: "pinnedExtensions"); changed("pinnedExtensions") }
    }

    var blockPopups: Bool {
        get { d.bool(forKey: "blockPopups") }
        set { d.set(newValue, forKey: "blockPopups"); changed("blockPopups") }
    }

    /// Site permission decisions ("origin|camera" → "allow"/"block").
    func permission(_ origin: String, _ kind: String) -> String? {
        (d.dictionary(forKey: "sitePermissions") as? [String: String])?["\(origin)|\(kind)"]
    }

    func setPermission(_ origin: String, _ kind: String, _ value: String?) {
        var all = (d.dictionary(forKey: "sitePermissions") as? [String: String]) ?? [:]
        all["\(origin)|\(kind)"] = value
        d.set(all, forKey: "sitePermissions")
    }

    var sitePermissions: [String: String] { (d.dictionary(forKey: "sitePermissions") as? [String: String]) ?? [:] }
    func clearSitePermissions() { d.removeObject(forKey: "sitePermissions") }

    /// Snapshot for the settings page.
    func snapshot() -> [String: Any] {
        [
            "searchEngine": searchEngine.id,
            "searchEngines": SearchEngine.all.map { ["id": $0.id, "name": $0.name] },
            "newTabPage": newTabPage,
            "customNewTabURL": customNewTabURL,
            "startup": startup,
            "startupPages": startupPages,
            "showBookmarksBar": showBookmarksBar,
            "showHomeButton": showHomeButton,
            "homeURL": homeURL,
            "showAppsShortcut": showAppsShortcut,
            "downloadDirectory": downloadDirectory.path,
            "askWhereToSave": askWhereToSave,
            "searchSuggestions": searchSuggestions,
            "safeBrowsing": safeBrowsing,
            "httpsUpgrade": httpsUpgrade,
            "theme": theme,
            "defaultZoom": defaultZoom,
            "profileName": profileName,
            "showFullURLs": showFullURLs,
            "autoplay": autoplay,
            "blockPopups": blockPopups,
            "isDefaultBrowser": DefaultBrowser.isDefault,
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
            "webkitVersion": Bundle(identifier: "com.apple.WebKit")?.infoDictionary?["CFBundleVersion"] as? String ?? "",
            "safariVersion": UserAgent.safariVersion,
            "sitePermissions": sitePermissions,
            "siteZooms": siteZooms,
        ]
    }

    /// Applies a value coming from the settings page.
    func set(_ key: String, _ value: Any) {
        switch key {
        case "searchEngine": if let s = value as? String { searchEngine = SearchEngine.byID(s) }
        case "newTabPage": if let s = value as? String { newTabPage = s }
        case "customNewTabURL": if let s = value as? String { customNewTabURL = s }
        case "startup": if let s = value as? String { startup = s }
        case "startupPages": if let a = value as? [String] { startupPages = a }
        case "showBookmarksBar": if let b = value as? Bool { showBookmarksBar = b }
        case "showHomeButton": if let b = value as? Bool { showHomeButton = b }
        case "homeURL": if let s = value as? String { homeURL = s }
        case "showAppsShortcut": if let b = value as? Bool { showAppsShortcut = b }
        case "askWhereToSave": if let b = value as? Bool { askWhereToSave = b }
        case "searchSuggestions": if let b = value as? Bool { searchSuggestions = b }
        case "safeBrowsing": if let b = value as? Bool { safeBrowsing = b }
        case "httpsUpgrade": if let b = value as? Bool { httpsUpgrade = b }
        case "theme": if let s = value as? String { theme = s }
        case "defaultZoom": if let n = value as? Double { defaultZoom = n }
        case "profileName": if let s = value as? String { profileName = s.trimmed.isEmpty ? "Person 1" : s.trimmed }
        case "showFullURLs": if let b = value as? Bool { showFullURLs = b }
        case "autoplay": if let b = value as? Bool { autoplay = b }
        case "blockPopups": if let b = value as? Bool { blockPopups = b }
        default: break
        }
    }
}

enum UserAgent {
    /// The installed Safari version, so sites treat Chromari exactly like Safari.
    static let safariVersion: String = {
        let plist = URL(fileURLWithPath: "/Applications/Safari.app/Contents/Info.plist")
        if let d = NSDictionary(contentsOf: plist), let v = d["CFBundleShortVersionString"] as? String { return v }
        return "26.0"
    }()

    static var applicationName: String { "Version/\(safariVersion) Safari/605.1.15" }
}

@MainActor
enum DefaultBrowser {
    static var isDefault: Bool {
        guard let u = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!) else { return false }
        return Bundle(url: u)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    static func makeDefault(completion: (() -> Void)? = nil) {
        let app = Bundle.main.bundleURL
        NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "http") { _ in
            NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "https") { _ in
                DispatchQueue.main.async { completion?() }
            }
        }
    }
}
