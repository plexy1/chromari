import AppKit

struct Suggestion: Equatable {
    enum Kind { case whatYouTyped, url, history, bookmark, search, openTab }
    var kind: Kind
    var title: String          // primary text
    var detail: String         // secondary (URL or "Google Search")
    var url: URL
    var fillText: String       // text placed in the omnibox when selected with arrows
    var isSearch: Bool

    static func == (a: Suggestion, b: Suggestion) -> Bool { a.url == b.url && a.kind == b.kind }
}

/// Produces omnibox suggestions from what-you-typed, history, bookmarks and the search engine.
@MainActor
final class AutocompleteController {
    var onResult: ((_ suggestions: [Suggestion], _ inline: String?) -> Void)?
    private var generation = 0
    private var remoteTask: URLSessionDataTask?
    private var remoteDebounce = Debouncer(delay: 0.06)
    private var lastHistory: [HistoryURL] = []
    private var lastRemote: [String] = []
    private var currentText = ""
    private var allowInline = true
    var isPrivate = false

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 4
        return URLSession(configuration: c)
    }()

    func start(_ text: String, allowInline: Bool) {
        generation += 1
        let gen = generation
        currentText = text
        self.allowInline = allowInline
        guard !text.trimmed.isEmpty else { stop(); onResult?([], nil); return }
        publish()
        HistoryStore.shared.suggestions(for: text) { [weak self] rows in
            guard let self, gen == self.generation else { return }
            self.lastHistory = rows
            self.publish()
        }
        if Settings.shared.searchSuggestions, URLFixer.fix(text) == nil || !text.contains(".") {
            remoteDebounce.call { [weak self] in self?.fetchRemote(text, gen: gen) }
        } else {
            lastRemote = []
        }
    }

    func stop() {
        generation += 1
        remoteTask?.cancel()
        remoteDebounce.cancel()
        lastHistory = []
        lastRemote = []
    }

    private func fetchRemote(_ text: String, gen: Int) {
        let engine = Settings.shared.searchEngine
        guard let tpl = engine.suggest else { return }
        let enc = text.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? text
        guard let url = URL(string: tpl.replacingOccurrences(of: "{q}", with: enc)) else { return }
        remoteTask?.cancel()
        remoteTask = Self.session.dataTask(with: url) { [weak self] data, _, _ in
            var list: [String] = []
            if let data {
                let str = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                if let obj = try? JSONSerialization.jsonObject(with: Data(str.utf8)) {
                    if let arr = obj as? [Any], arr.count > 1, let items = arr[1] as? [Any] {
                        list = items.compactMap { $0 as? String }
                    } else if let arr = obj as? [[String: Any]] {
                        list = arr.compactMap { $0["phrase"] as? String }
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                self.lastRemote = list
                self.publish()
            }
        }
        remoteTask?.resume()
    }

    /// Display string for matching (Chrome-style: no scheme, no www).
    static func matchString(_ url: String) -> String {
        var s = url.lowercased()
        for p in ["https://", "http://"] where s.hasPrefix(p) { s.removeFirst(p.count) }
        if s.hasPrefix("www.") { s.removeFirst(4) }
        return s
    }

    private func publish() {
        let text = currentText.trimmed
        let lower = text.lowercased()
        let engine = Settings.shared.searchEngine
        var out: [Suggestion] = []
        var inline: String?

        // Best history/bookmark URL that the typed text is a prefix of → inline autocomplete.
        var candidates: [(score: Int, url: String, title: String, kind: Suggestion.Kind)] = []
        for h in lastHistory {
            let m = Self.matchString(h.url)
            var score = h.typedCount * 20 + min(h.visitCount, 50) * 2
            if m.hasPrefix(lower) { score += 1000 }
            else if (URL(string: h.url)?.displayHost ?? "").hasPrefix(lower) { score += 600 }
            else if h.title.lowercased().hasPrefix(lower) { score += 200 }
            let age = Date().timeIntervalSince1970 - h.lastVisit
            if age < 86400 * 3 { score += 40 } else if age > 86400 * 60 { score -= 40 }
            candidates.append((score, h.url, h.title, .history))
        }
        for b in BookmarkStore.shared.bar.allURLs + BookmarkStore.shared.other.allURLs {
            guard let u = b.url else { continue }
            let m = Self.matchString(u)
            let t = b.title.lowercased()
            guard m.contains(lower) || t.contains(lower) else { continue }
            var score = 300
            if m.hasPrefix(lower) { score += 900 } else if t.hasPrefix(lower) { score += 300 }
            if let i = candidates.firstIndex(where: { $0.url == u }) { candidates[i].score += 150; continue }
            candidates.append((score, u, b.title, .bookmark))
        }
        candidates.sort { $0.score > $1.score }

        let typedURL = URLFixer.fix(text)
        let hasSpace = text.contains(" ")
        if allowInline, !hasSpace, !text.isEmpty, let best = candidates.first {
            // Inline-complete to the host first (Chrome prefers completing "goo" → "google.com").
            let m = Self.matchString(best.url)
            let host = URL(string: best.url)?.displayHost ?? ""
            let hostTrimmed = host
            let strong = lastHistory.first(where: { $0.url == best.url }).map { $0.typedCount > 0 || $0.visitCount >= 2 } ?? (best.kind == .bookmark)
            if strong {
                if hostTrimmed.hasPrefix(lower), hostTrimmed.count > lower.count {
                    inline = String(hostTrimmed.dropFirst(lower.count))
                    let target = URL(string: best.url).flatMap { u -> URL? in
                        var c = URLComponents(); c.scheme = u.scheme; c.host = u.host; c.port = u.port; c.path = "/"; return c.url
                    } ?? URL(string: best.url)!
                    out.append(Suggestion(kind: .url, title: hostTrimmed, detail: "", url: target, fillText: hostTrimmed, isSearch: false))
                } else if m.hasPrefix(lower), m.count > lower.count, let u = URL(string: best.url) {
                    inline = String(m.dropFirst(lower.count))
                    out.append(Suggestion(kind: best.kind == .bookmark ? .bookmark : .history, title: best.title, detail: m, url: u, fillText: m, isSearch: false))
                }
            }
        }

        // What you typed.
        let wyt: Suggestion
        if let typedURL {
            wyt = Suggestion(kind: .whatYouTyped, title: text, detail: "", url: typedURL, fillText: text, isSearch: false)
        } else {
            var q = text
            if q.hasPrefix("?") { q = String(q.dropFirst()).trimmed }
            wyt = Suggestion(kind: .whatYouTyped, title: q, detail: "\(engine.name) Search", url: engine.searchURL(q), fillText: text, isSearch: true)
        }
        if inline == nil { out.insert(wyt, at: 0) } else {
            // With inline URL first, offer the search second (like Chrome).
            let search = Suggestion(kind: .search, title: text, detail: "\(engine.name) Search", url: engine.searchURL(text), fillText: text, isSearch: true)
            out.append(search)
        }

        // History / bookmark URL rows.
        var urlRows = 0
        for c in candidates where urlRows < 3 {
            guard let u = URL(string: c.url), !out.contains(where: { $0.url.absoluteString == u.absoluteString }) else { continue }
            if c.score < 100 && urlRows >= 1 { break }
            let display = u.chromeDisplayString()
            out.append(Suggestion(kind: c.kind, title: c.title.isEmpty ? display : c.title, detail: display, url: u, fillText: display, isSearch: false))
            urlRows += 1
        }

        // Search suggestions.
        var sRows = 0
        for s in lastRemote where sRows < 5 {
            if s.lowercased() == lower { continue }
            if out.count >= 8 { break }
            let u = engine.searchURL(s)
            if out.contains(where: { $0.url == u }) { continue }
            out.append(Suggestion(kind: .search, title: s, detail: "", url: u, fillText: s, isSearch: true))
            sRows += 1
        }

        onResult?(Array(out.prefix(8)), inline)
    }
}
