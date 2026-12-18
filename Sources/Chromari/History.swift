import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct HistoryURL {
    let id: Int64
    let url: String
    let title: String
    let visitCount: Int
    let typedCount: Int
    let lastVisit: Double
}

/// Thin SQLite wrapper; all access happens on one serial queue.
final class SQLiteDB: @unchecked Sendable {
    private(set) var db: OpaquePointer?

    init?(path: String, readOnly: Bool = false) {
        let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        if sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK { return nil }
        sqlite3_busy_timeout(db, 2000)
    }

    deinit { sqlite3_close(db) }

    @discardableResult
    func exec(_ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }

    /// Runs a statement with bound parameters, calling `row` for each result row.
    @discardableResult
    func query(_ sql: String, _ params: [Any?] = [], row: ((OpaquePointer) -> Void)? = nil) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return false }
        defer { sqlite3_finalize(s) }
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case let v as String: sqlite3_bind_text(s, idx, v, -1, SQLITE_TRANSIENT)
            case let v as Int: sqlite3_bind_int64(s, idx, Int64(v))
            case let v as Int64: sqlite3_bind_int64(s, idx, v)
            case let v as Double: sqlite3_bind_double(s, idx, v)
            case let v as Bool: sqlite3_bind_int(s, idx, v ? 1 : 0)
            default: sqlite3_bind_null(s, idx)
            }
        }
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_ROW { row?(s) } else { return rc == SQLITE_DONE }
        }
    }

    var lastInsertID: Int64 { sqlite3_last_insert_rowid(db) }

    static func text(_ s: OpaquePointer, _ col: Int32) -> String {
        guard let c = sqlite3_column_text(s, col) else { return "" }
        return String(cString: c)
    }
}

/// Browsing history (urls + visits), used by the omnibox, History menu and history page.
final class HistoryStore: @unchecked Sendable {
    static let shared = HistoryStore()
    private let queue = DispatchQueue(label: "chromari.history", qos: .utility)
    private var db: SQLiteDB?

    private init() {
        queue.async { [self] in
            db = SQLiteDB(path: AppPaths.file("History.sqlite").path)
            db?.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
            db?.exec("""
            CREATE TABLE IF NOT EXISTS urls(id INTEGER PRIMARY KEY, url TEXT UNIQUE NOT NULL, title TEXT DEFAULT '',
              visit_count INTEGER DEFAULT 0, typed_count INTEGER DEFAULT 0, last_visit REAL DEFAULT 0, hidden INTEGER DEFAULT 0);
            CREATE TABLE IF NOT EXISTS visits(id INTEGER PRIMARY KEY, url_id INTEGER NOT NULL, visit_time REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS visits_time ON visits(visit_time);
            CREATE INDEX IF NOT EXISTS visits_url ON visits(url_id);
            CREATE INDEX IF NOT EXISTS urls_last ON urls(last_visit);
            """)
        }
    }

    private static func shouldRecord(_ url: URL) -> Bool {
        guard let s = url.scheme else { return false }
        return s == "http" || s == "https" || s == "file"
    }

    func addVisit(url: URL, title: String?, typed: Bool) {
        guard Self.shouldRecord(url) else { return }
        let u = url.absoluteString
        let t = title ?? ""
        let now = Date().timeIntervalSince1970
        queue.async { [self] in
            guard let db else { return }
            // Ignore an immediate duplicate of the most recent visit (reloads, SPA churn).
            var lastURL: String?
            var lastTime = 0.0
            db.query("SELECT u.url, v.visit_time FROM visits v JOIN urls u ON u.id = v.url_id ORDER BY v.id DESC LIMIT 1") { s in
                lastURL = SQLiteDB.text(s, 0); lastTime = sqlite3_column_double(s, 1)
            }
            db.query("INSERT INTO urls(url, title, visit_count, typed_count, last_visit) VALUES(?, ?, 0, 0, ?) ON CONFLICT(url) DO NOTHING", [u, t, now])
            var id: Int64 = 0
            db.query("SELECT id FROM urls WHERE url = ?", [u]) { s in id = sqlite3_column_int64(s, 0) }
            guard id != 0 else { return }
            if lastURL == u && now - lastTime < 30 {
                db.query("UPDATE urls SET last_visit = ?, typed_count = typed_count + ? WHERE id = ?", [now, typed ? 1 : 0, id])
                return
            }
            db.query("UPDATE urls SET visit_count = visit_count + 1, typed_count = typed_count + ?, last_visit = ?, title = CASE WHEN ? = '' THEN title ELSE ? END WHERE id = ?",
                     [typed ? 1 : 0, now, t, t, id])
            db.query("INSERT INTO visits(url_id, visit_time) VALUES(?, ?)", [id, now])
            self.notify()
        }
    }

    func updateTitle(url: URL, title: String) {
        guard Self.shouldRecord(url), !title.isEmpty else { return }
        let u = url.absoluteString
        queue.async { [self] in
            db?.query("UPDATE urls SET title = ? WHERE url = ?", [title, u])
        }
    }

    private func notify() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .historyChanged, object: nil) }
    }

    /// Omnibox candidates: URLs whose text or title contains all words of `text`.
    func suggestions(for text: String, limit: Int = 12, completion: @escaping @MainActor ([HistoryURL]) -> Void) {
        let words = text.lowercased().split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard !words.isEmpty else { DispatchQueue.main.async { completion([]) }; return }
        queue.async { [self] in
            var out: [HistoryURL] = []
            guard let db else { DispatchQueue.main.async { completion([]) }; return }
            var clauses: [String] = []
            var params: [Any?] = []
            for w in words {
                clauses.append("(instr(lower(url), ?) > 0 OR instr(lower(title), ?) > 0)")
                params += [w, w]
            }
            let sql = "SELECT id, url, title, visit_count, typed_count, last_visit FROM urls WHERE hidden = 0 AND \(clauses.joined(separator: " AND ")) ORDER BY (typed_count * 4 + visit_count) DESC, last_visit DESC LIMIT 200"
            db.query(sql, params) { s in
                out.append(HistoryURL(id: sqlite3_column_int64(s, 0), url: SQLiteDB.text(s, 1), title: SQLiteDB.text(s, 2),
                                      visitCount: Int(sqlite3_column_int(s, 3)), typedCount: Int(sqlite3_column_int(s, 4)),
                                      lastVisit: sqlite3_column_double(s, 5)))
            }
            let result = Array(out.prefix(max(limit, 200)))
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// History page query: visits newest first.
    func visits(search: String, before: Double?, limit: Int, completion: @escaping @MainActor ([[String: Any]]) -> Void) {
        queue.async { [self] in
            var rows: [[String: Any]] = []
            var params: [Any?] = []
            var sql = "SELECT v.id, v.visit_time, u.url, u.title FROM visits v JOIN urls u ON u.id = v.url_id WHERE 1"
            if let before { sql += " AND v.visit_time < ?"; params.append(before) }
            for w in search.lowercased().split(separator: " ") {
                sql += " AND (instr(lower(u.url), ?) > 0 OR instr(lower(u.title), ?) > 0)"
                params += [String(w), String(w)]
            }
            sql += " ORDER BY v.visit_time DESC LIMIT ?"
            params.append(limit)
            db?.query(sql, params) { s in
                rows.append(["id": sqlite3_column_int64(s, 0), "time": sqlite3_column_double(s, 1),
                             "url": SQLiteDB.text(s, 2), "title": SQLiteDB.text(s, 3)])
            }
            DispatchQueue.main.async { completion(rows) }
        }
    }

    func recent(limit: Int, completion: @escaping @MainActor ([HistoryURL]) -> Void) {
        queue.async { [self] in
            var out: [HistoryURL] = []
            db?.query("SELECT id, url, title, visit_count, typed_count, last_visit FROM urls WHERE hidden = 0 ORDER BY last_visit DESC LIMIT ?", [limit]) { s in
                out.append(HistoryURL(id: sqlite3_column_int64(s, 0), url: SQLiteDB.text(s, 1), title: SQLiteDB.text(s, 2),
                                      visitCount: Int(sqlite3_column_int(s, 3)), typedCount: Int(sqlite3_column_int(s, 4)),
                                      lastVisit: sqlite3_column_double(s, 5)))
            }
            DispatchQueue.main.async { completion(out) }
        }
    }

    func mostVisited(limit: Int, completion: @escaping @MainActor ([HistoryURL]) -> Void) {
        let since = Date().timeIntervalSince1970 - 60 * 60 * 24 * 60
        queue.async { [self] in
            var out: [HistoryURL] = []
            db?.query("SELECT id, url, title, visit_count, typed_count, last_visit FROM urls WHERE hidden = 0 AND last_visit > ? AND url LIKE 'http%' ORDER BY (typed_count * 3 + visit_count) DESC LIMIT ?", [since, limit * 4]) { s in
                out.append(HistoryURL(id: sqlite3_column_int64(s, 0), url: SQLiteDB.text(s, 1), title: SQLiteDB.text(s, 2),
                                      visitCount: Int(sqlite3_column_int(s, 3)), typedCount: Int(sqlite3_column_int(s, 4)),
                                      lastVisit: sqlite3_column_double(s, 5)))
            }
            // One entry per host.
            var seen = Set<String>()
            let unique = out.filter { h in
                let host = URL(string: h.url)?.displayHost ?? h.url
                return seen.insert(host).inserted
            }
            DispatchQueue.main.async { completion(Array(unique.prefix(limit))) }
        }
    }

    func deleteVisits(ids: [Int64], completion: (@MainActor () -> Void)? = nil) {
        queue.async { [self] in
            guard let db else { return }
            db.exec("BEGIN")
            var affected = Set<Int64>()
            for id in ids {
                db.query("SELECT url_id FROM visits WHERE id = ?", [id]) { s in affected.insert(sqlite3_column_int64(s, 0)) }
                db.query("DELETE FROM visits WHERE id = ?", [id])
            }
            for uid in affected {
                var remaining = 0
                db.query("SELECT COUNT(*) FROM visits WHERE url_id = ?", [uid]) { s in remaining = Int(sqlite3_column_int(s, 0)) }
                if remaining == 0 {
                    db.query("DELETE FROM urls WHERE id = ?", [uid])
                } else {
                    db.query("UPDATE urls SET visit_count = ?, last_visit = (SELECT MAX(visit_time) FROM visits WHERE url_id = ?) WHERE id = ?", [remaining, uid, uid])
                }
            }
            db.exec("COMMIT")
            self.notify()
            DispatchQueue.main.async { completion?() }
        }
    }

    func deleteURL(_ url: String) {
        queue.async { [self] in
            guard let db else { return }
            var id: Int64 = 0
            db.query("SELECT id FROM urls WHERE url = ?", [url]) { s in id = sqlite3_column_int64(s, 0) }
            db.query("DELETE FROM visits WHERE url_id = ?", [id])
            db.query("DELETE FROM urls WHERE id = ?", [id])
            self.notify()
        }
    }

    /// Deletes history since `since` (nil = all time).
    func clear(since: Date?, completion: (@MainActor () -> Void)? = nil) {
        queue.async { [self] in
            guard let db else { return }
            if let since {
                let t = since.timeIntervalSince1970
                db.query("DELETE FROM visits WHERE visit_time >= ?", [t])
                db.query("DELETE FROM urls WHERE last_visit >= ? AND id NOT IN (SELECT DISTINCT url_id FROM visits)", [t])
                db.query("UPDATE urls SET visit_count = (SELECT COUNT(*) FROM visits WHERE visits.url_id = urls.id), last_visit = (SELECT MAX(visit_time) FROM visits WHERE visits.url_id = urls.id) WHERE last_visit >= ?", [t])
            } else {
                db.exec("DELETE FROM visits; DELETE FROM urls;")
            }
            db.exec("VACUUM")
            self.notify()
            DispatchQueue.main.async { completion?() }
        }
    }

    /// Imports Chrome's History SQLite (a copy). Returns the number of URLs imported.
    func importChrome(historyCopy: URL, completion: @escaping @MainActor (Int) -> Void) {
        queue.async { [self] in
            guard let src = SQLiteDB(path: historyCopy.path, readOnly: true), let db else {
                DispatchQueue.main.async { completion(0) }; return
            }
            var rows: [(String, String, Int, Int, Double)] = []
            src.query("SELECT url, title, visit_count, typed_count, last_visit_time FROM urls WHERE hidden = 0 ORDER BY last_visit_time DESC LIMIT 20000") { s in
                let t = Double(sqlite3_column_int64(s, 4)) / 1_000_000 - 11_644_473_600
                rows.append((SQLiteDB.text(s, 0), SQLiteDB.text(s, 1), Int(sqlite3_column_int(s, 2)), Int(sqlite3_column_int(s, 3)), t))
            }
            var visits: [(String, Double)] = []
            src.query("SELECT u.url, v.visit_time FROM visits v JOIN urls u ON u.id = v.url ORDER BY v.visit_time DESC LIMIT 30000") { s in
                visits.append((SQLiteDB.text(s, 0), Double(sqlite3_column_int64(s, 1)) / 1_000_000 - 11_644_473_600))
            }
            db.exec("BEGIN")
            for r in rows where r.0.hasPrefix("http") || r.0.hasPrefix("file") {
                db.query("""
                INSERT INTO urls(url, title, visit_count, typed_count, last_visit) VALUES(?, ?, ?, ?, ?)
                ON CONFLICT(url) DO UPDATE SET visit_count = max(visit_count, excluded.visit_count),
                  typed_count = max(typed_count, excluded.typed_count), last_visit = max(last_visit, excluded.last_visit),
                  title = CASE WHEN title = '' THEN excluded.title ELSE title END
                """, [r.0, r.1, r.2, r.3, r.4])
            }
            for v in visits {
                db.query("INSERT INTO visits(url_id, visit_time) SELECT id, ? FROM urls WHERE url = ? AND NOT EXISTS (SELECT 1 FROM visits WHERE url_id = urls.id AND visit_time = ?)", [v.1, v.0, v.1])
            }
            db.exec("COMMIT")
            self.notify()
            let n = rows.count
            DispatchQueue.main.async { completion(n) }
        }
    }
}
