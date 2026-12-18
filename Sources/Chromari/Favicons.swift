import AppKit
import SQLite3

/// Favicon cache keyed by host (memory + disk), with background fetching.
@MainActor
final class FaviconStore {
    static let shared = FaviconStore()
    private var memory: [String: NSImage] = [:]
    private var missing = Set<String>()
    private var inflight = Set<String>()
    private let dir = AppPaths.dir("Favicons")
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(UserAgent.applicationName)"]
        return URLSession(configuration: c)
    }()

    private func key(_ url: URL) -> String? {
        if url.isInternal { return nil }
        return url.host?.lowercased()
    }

    private func file(_ key: String) -> URL { dir.appendingPathComponent(key.sha1 + ".png") }

    func image(for url: URL?) -> NSImage? {
        guard let url, let k = key(url) else { return nil }
        if let img = memory[k] { return img }
        if missing.contains(k) { return nil }
        if let data = try? Data(contentsOf: file(k)), let img = NSImage(data: data) {
            memory[k] = img
            return img
        }
        missing.insert(k)
        return nil
    }

    /// PNG data for internal pages (served via chromari://favicon?url=…).
    func pngData(for url: URL) -> Data? {
        guard let k = key(url) else { return nil }
        if let d = try? Data(contentsOf: file(k)) { return d }
        return nil
    }

    func store(_ data: Data, for url: URL) {
        guard let k = key(url), let img = NSImage(data: data), img.size.width > 0 else { return }
        guard let png = Self.normalizedPNG(img) else { return }
        memory[k] = NSImage(data: png) ?? img
        missing.remove(k)
        writeAtomically(png, to: file(k))
        NotificationCenter.default.post(name: .faviconsChanged, object: nil, userInfo: ["host": k])
    }

    /// Re-encodes to a 32×32 PNG (picking the best representation for ICO files).
    static func normalizedPNG(_ img: NSImage) -> Data? {
        let target = NSSize(width: 32, height: 32)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        img.draw(in: NSRect(origin: .zero, size: target), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// Fetches icon candidates reported by a page (best first), falling back to /favicon.ico.
    func fetch(candidates: [URL], for pageURL: URL, completion: (@MainActor (NSImage?) -> Void)? = nil) {
        guard let k = key(pageURL) else { return }
        var list = candidates
        if let fallback = URL(string: "/favicon.ico", relativeTo: pageURL)?.absoluteURL, !list.contains(fallback) { list.append(fallback) }
        tryNext(list, pageURL: pageURL, key: k, completion: completion)
    }

    private func tryNext(_ list: [URL], pageURL: URL, key: String, completion: (@MainActor (NSImage?) -> Void)?) {
        guard let first = list.first else { completion?(nil); return }
        let rest = Array(list.dropFirst())
        if first.scheme == "data" {
            if let d = try? Data(contentsOf: first), NSImage(data: d) != nil {
                store(d, for: pageURL); completion?(memory[key]); return
            }
            tryNext(rest, pageURL: pageURL, key: key, completion: completion); return
        }
        session.dataTask(with: first) { data, resp, _ in
            let ok = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            DispatchQueue.main.async {
                if ok, let data, data.count > 0, NSImage(data: data) != nil {
                    self.store(data, for: pageURL)
                    completion?(self.memory[key])
                } else {
                    self.tryNext(rest, pageURL: pageURL, key: key, completion: completion)
                }
            }
        }.resume()
    }

    /// For bookmarks without a cached icon: fetch the site's icon in the background.
    func ensureIcon(for url: URL) {
        guard url.isWebURL, let k = key(url), image(for: url) == nil, !inflight.contains(k) else { return }
        inflight.insert(k)
        // Try parsing the page's <link rel=icon> first, then /favicon.ico.
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        session.dataTask(with: req) { data, _, _ in
            var candidates: [URL] = []
            if let data, let html = String(data: data.prefix(200_000), encoding: .utf8) ?? String(data: data.prefix(200_000), encoding: .isoLatin1) {
                candidates = Self.iconLinks(in: html, base: url)
            }
            DispatchQueue.main.async {
                self.fetch(candidates: candidates, for: url) { _ in self.inflight.remove(k) }
            }
        }.resume()
    }

    nonisolated static func iconLinks(in html: String, base: URL) -> [URL] {
        let ns = html as NSString
        guard let re = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: .caseInsensitive) else { return [] }
        var scored: [(Int, URL)] = []
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: m.range)
            guard let rel = attr("rel", tag)?.lowercased(), rel.contains("icon"), !rel.contains("mask"),
                  let href = attr("href", tag), let u = URL(string: href, relativeTo: base)?.absoluteURL else { continue }
            var score = rel.contains("apple-touch") ? 2 : 5
            if let sizes = attr("sizes", tag), let n = Int(sizes.split(separator: "x").first ?? "") {
                score = n >= 32 && n <= 64 ? 9 : (n > 64 ? 6 : 4)
            }
            if href.lowercased().hasSuffix(".svg") { score = 7 }
            scored.append((score, u))
        }
        return scored.sorted { $0.0 > $1.0 }.map(\.1)
    }

    nonisolated private static func attr(_ name: String, _ tag: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "\\b\(name)\\s*=\\s*(\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", options: .caseInsensitive),
              let m = re.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)) else { return nil }
        for i in 2...4 where m.range(at: i).location != NSNotFound { return (tag as NSString).substring(with: m.range(at: i)) }
        return nil
    }

    /// Copies favicons for the given page URLs out of Chrome's "Favicons" database copy.
    func importChromeFavicons(dbCopy: URL, pages: [URL]) -> Int {
        guard let db = SQLiteDB(path: dbCopy.path, readOnly: true) else { return 0 }
        var count = 0
        var doneHosts = Set<String>()
        for page in pages {
            guard let host = page.host?.lowercased(), !doneHosts.contains(host) else { continue }
            var best: Data?
            var bestWidth = 0
            let sql = """
            SELECT b.image_data, b.width FROM icon_mapping m JOIN favicon_bitmaps b ON b.icon_id = m.icon_id
            WHERE m.page_url = ? OR m.page_url = ? ORDER BY b.width DESC
            """
            let alt = page.absoluteString.hasSuffix("/") ? String(page.absoluteString.dropLast()) : page.absoluteString + "/"
            db.query(sql, [page.absoluteString, alt]) { s in
                let w = Int(sqlite3_column_int(s, 1))
                guard let blob = sqlite3_column_blob(s, 0) else { return }
                let n = Int(sqlite3_column_bytes(s, 0))
                if best == nil || (abs(w - 32) < abs(bestWidth - 32)) {
                    best = Data(bytes: blob, count: n); bestWidth = w
                }
            }
            if best == nil {
                // Any icon recorded for the same host.
                db.query("SELECT b.image_data, b.width FROM icon_mapping m JOIN favicon_bitmaps b ON b.icon_id = m.icon_id WHERE m.page_url LIKE ? ORDER BY b.width DESC LIMIT 4",
                         ["%://\(host)/%"]) { s in
                    let w = Int(sqlite3_column_int(s, 1))
                    guard let blob = sqlite3_column_blob(s, 0) else { return }
                    if best == nil || abs(w - 32) < abs(bestWidth - 32) {
                        best = Data(bytes: blob, count: Int(sqlite3_column_bytes(s, 0))); bestWidth = w
                    }
                }
            }
            if let best {
                store(best, for: page)
                doneHosts.insert(host)
                count += 1
            }
        }
        return count
    }

    func clearAll() {
        memory.removeAll()
        missing.removeAll()
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}
