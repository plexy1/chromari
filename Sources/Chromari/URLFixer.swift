import Foundation

/// Turns omnibox input into a URL, following Chrome's heuristics:
/// explicit schemes, host-like text (domain.tld, localhost, IPs, host:port), file paths,
/// otherwise nil (meaning: search).
enum URLFixer {
    static let knownSchemes: Set<String> = ["http", "https", "file", "about", "data", "blob", "ftp", "mailto", "tel",
                                            "javascript", InternalScheme.name, "webkit-extension", "view-source"]

    private static let tlds: Set<String> = {
        let common = "com net org edu gov mil int io co ai app dev me tv info biz xyz online site tech store blog cloud page gg ly to fm sh so is it in us uk ca de fr jp cn ru br au nl es se no fi dk pl ch at be cz pt gr hu ro ie nz za mx ar cl kr tw hk sg my th vn id ph tr il ae sa pk ng ke eg ua by kz lt lv ee sk si hr rs bg md ge am az uz news live studio design art club shop top win site fun space wiki one pro mobi name museum travel jobs cat aero coop asia post int arpa local test localhost onion zone systems network today email digital media agency link click work world life love best social games game codes download cc ws la fm am me eu tk ml ga cf gq su nu ac sc vc lc gs ms mn ninja rocks guru tools academy center company solutions services support software technology"
        return Set(common.split(separator: " ").map(String.init))
    }()

    static func fix(_ raw: String) -> URL? {
        var text = raw.trimmed
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("?") { return nil }   // forced search

        // chrome:// → chromari://
        if text.lowercased().hasPrefix("chrome://") {
            text = InternalScheme.name + "://" + text.dropFirst("chrome://".count)
        }
        if text.lowercased().hasPrefix("about:") {
            let page = text.dropFirst(6).lowercased()
            if page == "blank" || page == "srcdoc" { return URL(string: text) }
            return InternalScheme.url(String(page))
        }

        // Local file paths.
        if text.hasPrefix("/") || text.hasPrefix("~/") {
            let path = (text as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        }

        // Explicit scheme.
        if let colon = text.firstIndex(of: ":") {
            let scheme = text[..<colon].lowercased()
            if knownSchemes.contains(scheme) {
                if scheme == "http" || scheme == "https" || scheme == "ftp" || scheme == InternalScheme.name {
                    if !text.contains("://") { text = scheme + "://" + text[text.index(after: colon)...] }
                }
                return URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? text)
            }
        }

        if text.contains(" ") { return nil }

        // Split host part.
        let hostPart = text.split(whereSeparator: { "/?#".contains($0) }).first.map(String.init) ?? text
        var host = hostPart
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        var port: String?
        if host.hasPrefix("[") {
            // IPv6 literal
            return URL(string: "http://" + text)
        }
        if let c = host.lastIndex(of: ":") {
            port = String(host[host.index(after: c)...])
            host = String(host[..<c])
            if let p = port, !p.isEmpty, !p.allSatisfy(\.isNumber) { return nil }
        }
        let lower = host.lowercased()

        if lower == "localhost" || lower.hasSuffix(".localhost") || isIPv4(lower) {
            return URL(string: "http://" + text)
        }
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count >= 2, labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) {
            let tld = String(labels.last!)
            if tlds.contains(tld) || (tld.count >= 2 && tld.allSatisfy(\.isLetter) && port != nil) || tld.hasPrefix("xn--") {
                return URL(string: "https://" + text) ?? URL(string: "https://" + (text.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? text))
            }
        }
        // Single word with port, e.g. "myserver:8080"
        if port != nil, !lower.isEmpty, lower.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) {
            return URL(string: "http://" + text)
        }
        return nil
    }

    static func isIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { p in Int(p).map { $0 >= 0 && $0 <= 255 } ?? false }
    }

    /// Input → URL to load (URL or search).
    @MainActor
    static func destination(for input: String) -> URL {
        if let u = fix(input) { return u }
        var q = input.trimmed
        if q.hasPrefix("?") { q.removeFirst(); q = q.trimmed }
        return Settings.shared.searchEngine.searchURL(q)
    }
}
