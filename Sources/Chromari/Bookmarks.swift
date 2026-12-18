import AppKit

final class BookmarkNode: Codable {
    var id: String
    var title: String
    var url: String?
    var children: [BookmarkNode]?
    var dateAdded: Double

    var isFolder: Bool { url == nil }
    var urlValue: URL? { url.flatMap(URL.init(string:)) }

    init(id: String = UUID().uuidString, title: String, url: String?, children: [BookmarkNode]? = nil) {
        self.id = id
        self.title = title
        self.url = url
        self.children = url == nil ? (children ?? []) : nil
        self.dateAdded = Date().timeIntervalSince1970
    }

    func json(depth: Int = 99) -> [String: Any] {
        var d: [String: Any] = ["id": id, "title": title, "dateAdded": dateAdded]
        if let url { d["url"] = url }
        if let children, depth > 0 { d["children"] = children.map { $0.json(depth: depth - 1) } }
        return d
    }

    /// All URL bookmarks below this node.
    var allURLs: [BookmarkNode] {
        if !isFolder { return [self] }
        return (children ?? []).flatMap { $0.allURLs }
    }
}

@MainActor
final class BookmarkStore {
    static let shared = BookmarkStore()

    private(set) var bar: BookmarkNode
    private(set) var other: BookmarkNode
    private let fileURL = AppPaths.file("Bookmarks.json")
    private let saver = Debouncer(delay: 0.5)
    private var urlIndex: [String: BookmarkNode] = [:]

    private struct Root: Codable { var bar: BookmarkNode; var other: BookmarkNode }

    private init() {
        if let data = try? Data(contentsOf: fileURL), let root = try? JSONDecoder().decode(Root.self, from: data) {
            bar = root.bar
            other = root.other
        } else {
            bar = BookmarkNode(id: "bar", title: "Bookmarks bar", url: nil)
            other = BookmarkNode(id: "other", title: "Other bookmarks", url: nil)
        }
        rebuildIndex()
    }

    var roots: [BookmarkNode] { [bar, other] }
    var isEmpty: Bool { (bar.children ?? []).isEmpty && (other.children ?? []).isEmpty }

    private func rebuildIndex() {
        urlIndex = [:]
        for n in bar.allURLs + other.allURLs { if let u = n.url { urlIndex[Self.key(u)] = n } }
    }

    private static func key(_ url: String) -> String {
        var s = url
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }

    func bookmark(for url: URL?) -> BookmarkNode? {
        guard let url else { return nil }
        return urlIndex[Self.key(url.absoluteString)]
    }

    func node(id: String) -> BookmarkNode? { find(id: id, in: bar) ?? find(id: id, in: other) }

    private func find(id: String, in node: BookmarkNode) -> BookmarkNode? {
        if node.id == id { return node }
        for c in node.children ?? [] { if let f = find(id: id, in: c) { return f } }
        return nil
    }

    func parent(of target: BookmarkNode) -> BookmarkNode? {
        func walk(_ n: BookmarkNode) -> BookmarkNode? {
            for c in n.children ?? [] {
                if c === target { return n }
                if let p = walk(c) { return p }
            }
            return nil
        }
        return walk(bar) ?? walk(other)
    }

    func allFolders() -> [(BookmarkNode, Int)] {
        var out: [(BookmarkNode, Int)] = []
        func walk(_ n: BookmarkNode, _ depth: Int) {
            out.append((n, depth))
            for c in n.children ?? [] where c.isFolder { walk(c, depth + 1) }
        }
        walk(bar, 0)
        walk(other, 0)
        return out
    }

    func changed() {
        rebuildIndex()
        NotificationCenter.default.post(name: .bookmarksChanged, object: nil)
        saver.call { [weak self] in self?.save() }
    }

    func save() {
        if let data = try? JSONEncoder().encode(Root(bar: bar, other: other)) { writeAtomically(data, to: fileURL) }
    }

    func flush() { saver.flush { save() } }

    @discardableResult
    func add(title: String, url: String?, to parent: BookmarkNode? = nil, at index: Int? = nil) -> BookmarkNode {
        let p = parent ?? bar
        let n = BookmarkNode(title: title, url: url)
        if p.children == nil { p.children = [] }
        let i = min(max(0, index ?? p.children!.count), p.children!.count)
        p.children!.insert(n, at: i)
        changed()
        if let url, let u = URL(string: url) { FaviconStore.shared.ensureIcon(for: u) }
        return n
    }

    func remove(_ node: BookmarkNode) {
        guard node !== bar, node !== other, let p = parent(of: node) else { return }
        p.children?.removeAll { $0 === node }
        changed()
    }

    func update(_ node: BookmarkNode, title: String?, url: String?) {
        if let title { node.title = title }
        if let url, !node.isFolder { node.url = url }
        changed()
    }

    func move(_ node: BookmarkNode, to newParent: BookmarkNode, index: Int) {
        guard node !== bar, node !== other, newParent.isFolder, let old = parent(of: node) else { return }
        // Prevent moving a folder into itself.
        var cursor: BookmarkNode? = newParent
        while let c = cursor { if c === node { return }; cursor = parent(of: c) }
        var idx = index
        if old === newParent, let cur = old.children?.firstIndex(where: { $0 === node }), cur < idx { idx -= 1 }
        old.children?.removeAll { $0 === node }
        if newParent.children == nil { newParent.children = [] }
        newParent.children!.insert(node, at: min(max(0, idx), newParent.children!.count))
        changed()
    }

    // MARK: Chrome import (Bookmarks JSON)

    /// Imports a Chrome "Bookmarks" file. When we are empty the structure is adopted directly,
    /// otherwise it is added as an "Imported from Chrome" folder.
    func importChromeJSON(_ data: Data) throws -> Int {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roots = obj["roots"] as? [String: Any] else {
            throw NSError(domain: "Chromari", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not a Chrome bookmarks file."])
        }
        func convert(_ d: [String: Any]) -> BookmarkNode? {
            let title = d["name"] as? String ?? ""
            if (d["type"] as? String) == "url" {
                guard let url = d["url"] as? String else { return nil }
                let n = BookmarkNode(title: title, url: url)
                if let s = d["date_added"] as? String, let v = Double(s) { n.dateAdded = v / 1_000_000 - 11_644_473_600 }
                return n
            }
            let kids = (d["children"] as? [[String: Any]] ?? []).compactMap(convert)
            return BookmarkNode(title: title, url: nil, children: kids)
        }
        let barNode = (roots["bookmark_bar"] as? [String: Any]).flatMap(convert)
        let otherNode = (roots["other"] as? [String: Any]).flatMap(convert)
        let syncedNode = (roots["synced"] as? [String: Any]).flatMap(convert)
        var count = 0
        if isEmpty {
            bar.children = barNode?.children ?? []
            other.children = (otherNode?.children ?? [])
            if let s = syncedNode, !(s.children ?? []).isEmpty {
                s.title = "Mobile bookmarks"
                other.children!.append(s)
            }
            count = bar.allURLs.count + other.allURLs.count
        } else {
            let folder = BookmarkNode(title: "Imported from Chrome", url: nil)
            if let b = barNode { b.title = "Bookmarks bar"; folder.children!.append(b) }
            if let o = otherNode, !(o.children ?? []).isEmpty { folder.children!.append(contentsOf: o.children!) }
            other.children!.append(folder)
            count = folder.allURLs.count
        }
        changed()
        return count
    }

    // MARK: Netscape HTML import/export

    func importHTML(_ html: String) -> Int {
        // Minimal Netscape bookmark parser.
        let folder = BookmarkNode(title: "Imported", url: nil)
        var stack: [BookmarkNode] = [folder]
        var pendingFolderTitle: String?
        let scanner = html as NSString
        let regex = try! NSRegularExpression(pattern: "<DT><H3[^>]*>(.*?)</H3>|<DT><A[^>]*HREF=\"([^\"]*)\"[^>]*>(.*?)</A>|<DL>|</DL>", options: [.caseInsensitive, .dotMatchesLineSeparators])
        var count = 0
        for m in regex.matches(in: html, range: NSRange(location: 0, length: scanner.length)) {
            let token = scanner.substring(with: m.range).uppercased()
            if token.hasPrefix("<DT><H3") {
                pendingFolderTitle = decodeEntities(scanner.substring(with: m.range(at: 1)))
            } else if token.hasPrefix("<DT><A") {
                let url = decodeEntities(scanner.substring(with: m.range(at: 2)))
                let title = decodeEntities(scanner.substring(with: m.range(at: 3)))
                stack.last!.children!.append(BookmarkNode(title: title, url: url))
                count += 1
            } else if token == "<DL>" {
                if let t = pendingFolderTitle {
                    let f = BookmarkNode(title: t, url: nil)
                    stack.last!.children!.append(f)
                    stack.append(f)
                    pendingFolderTitle = nil
                } else if stack.count > 1 || !(stack.last!.children ?? []).isEmpty {
                    stack.append(stack.last!)
                }
            } else if token == "</DL>" {
                if stack.count > 1 { stack.removeLast() }
            }
        }
        if count > 0 {
            if isEmpty, let first = folder.children?.first, first.isFolder, folder.children!.count == 1 {
                bar.children = first.children
            } else {
                other.children!.append(folder)
            }
            changed()
        }
        return count
    }

    private func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
    }

    func exportHTML() -> String {
        var out = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>

        """
        func walk(_ n: BookmarkNode, _ indent: String) {
            for c in n.children ?? [] {
                let added = Int(c.dateAdded)
                if c.isFolder {
                    out += "\(indent)<DT><H3 ADD_DATE=\"\(added)\">\(c.title.htmlEscaped)</H3>\n\(indent)<DL><p>\n"
                    walk(c, indent + "    ")
                    out += "\(indent)</DL><p>\n"
                } else {
                    out += "\(indent)<DT><A HREF=\"\(c.url!.htmlEscaped)\" ADD_DATE=\"\(added)\">\(c.title.htmlEscaped)</A>\n"
                }
            }
        }
        out += "    <DT><H3 PERSONAL_TOOLBAR_FOLDER=\"true\">Bookmarks bar</H3>\n    <DL><p>\n"
        walk(bar, "        ")
        out += "    </DL><p>\n"
        walk(other, "    ")
        out += "</DL><p>\n"
        return out
    }
}
