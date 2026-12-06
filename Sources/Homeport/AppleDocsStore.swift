import Foundation
import SQLite3

final class AppleDocsStore {
    static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/homeport/appledocs.sqlite")
    private static let schema = """
        CREATE TABLE IF NOT EXISTS frameworks(
          name TEXT PRIMARY KEY, title TEXT, abstract TEXT, pages INTEGER, indexed_at TEXT, last_error TEXT);
        CREATE TABLE IF NOT EXISTS docs(
          id INTEGER PRIMARY KEY, path TEXT UNIQUE, sha TEXT, framework TEXT, source TEXT,
          title TEXT, kind TEXT, role_heading TEXT, platforms TEXT, abstract TEXT,
          deprecated INTEGER, beta INTEGER, url TEXT, body TEXT, fetched_at TEXT);
        CREATE INDEX IF NOT EXISTS docs_fw ON docs(framework);
        CREATE INDEX IF NOT EXISTS docs_title ON docs(title COLLATE NOCASE);
        CREATE TABLE IF NOT EXISTS chunks(
          id INTEGER PRIMARY KEY, doc_id INTEGER REFERENCES docs(id) ON DELETE CASCADE,
          ord INTEGER, heading TEXT, text TEXT);
        CREATE INDEX IF NOT EXISTS chunks_doc ON chunks(doc_id);
        CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
          title, heading, text, tokenize='porter unicode61');
        CREATE TRIGGER IF NOT EXISTS chunks_delete AFTER DELETE ON chunks BEGIN
          DELETE FROM chunks_fts WHERE rowid = OLD.id;
        END;
        """
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let docColumns = "path, title, kind, role_heading, platforms, abstract, deprecated, beta, body"
    private static let symbolMatch = "(d.title = ? COLLATE NOCASE OR d.title LIKE ? ESCAPE '\\')"
    private static let stop = Set("""
        a an and are as at be by can do does for from has have how i in is it its me my of on or our
        should so that the their them then there these this to use used using was we what when where which who
        why will with you your about into than also any all get set doing make apple swift
        """.split(whereSeparator: \.isWhitespace))

    private let db: OpaquePointer

    init(path: URL = AppleDocsStore.path) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(path.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
        guard status == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw ToolError("Could not open the Apple documentation cache (SQLite code \(status)).")
        }
        db = handle
        try check(sqlite3_busy_timeout(db, 5_000))
        try exec("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")
        try exec(Self.schema)
    }

    deinit { sqlite3_close(db) }

    static func chunks(_ body: String) -> [(heading: String, text: String)] {
        let maxLength = 3_200
        var result: [(heading: String, text: String)] = []
        var headings: [(level: Int, text: String)] = []
        var lines: [String] = []
        var fence = 0

        func flush() {
            let heading = headings.map(\.text).joined(separator: " > ")
            var text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            lines.removeAll(keepingCapacity: true)
            while !text.isEmpty {
                let prefix = text.prefix(maxLength)
                var end = prefix.endIndex
                if end != text.endIndex, let paragraph = prefix.range(of: "\n\n", options: .backwards),
                   text.distance(from: text.startIndex, to: paragraph.lowerBound) > maxLength / 3 {
                    end = paragraph.lowerBound
                }
                result.append((heading, String(text[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)))
                text = text[end...].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        for line in body.components(separatedBy: .newlines) {
            let trimmed = line.drop(while: { $0.isWhitespace })
            let ticks = trimmed.prefix(while: { $0 == "`" }).count
            if ticks >= 3 {
                if fence == 0 { fence = ticks }
                else if ticks >= fence && trimmed.dropFirst(ticks).allSatisfy(\.isWhitespace) { fence = 0 }
            } else if fence == 0 {
                let level = line.prefix(while: { $0 == "#" }).count
                if (1...6).contains(level), line.dropFirst(level).first?.isWhitespace == true {
                    flush()
                    while let last = headings.last, last.level >= level { headings.removeLast() }
                    headings.append((level, line.dropFirst(level).trimmingCharacters(in: .whitespaces)))
                }
            }
            lines.append(line)
        }
        flush()
        return result
    }

    func lookup(path: String, symbol: String?) throws -> AppleDoc? {
        func doc(_ row: OpaquePointer) -> AppleDoc {
            AppleDoc(path: string(row, 0), title: string(row, 1), kind: string(row, 2),
                     roleHeading: string(row, 3), platforms: string(row, 4), abstract: string(row, 5),
                     deprecated: sqlite3_column_int(row, 6) != 0, beta: sqlite3_column_int(row, 7) != 0, body: string(row, 8))
        }
        if let match = try rows("SELECT \(Self.docColumns) FROM docs WHERE path = ?", [path], doc).first { return match }
        guard let symbol, let args = Self.symbolArguments(symbol) else { return nil }
        return try rows("""
            SELECT \(Self.docColumns) FROM docs d WHERE \(Self.symbolMatch)
            ORDER BY d.title != ? COLLATE NOCASE, length(d.path), d.path LIMIT 1
            """, args + [symbol], doc).first
    }

    func hasPages() throws -> Bool {
        try !rows("SELECT 1 FROM docs LIMIT 1") { _ in true }.isEmpty
    }

    func search(_ query: String, framework: String?, kind: String?, limit: Int) throws -> [JSONObject] {
        let columns = "c.id, c.heading, c.text, d.path, d.title, d.kind, d.role_heading, d.framework, d.platforms, d.deprecated, d.url"
        var filter = ""
        var args: [String] = []
        if let framework, !framework.isEmpty {
            filter += " AND d.framework = ?"
            args.append(framework.lowercased())
        }
        if let kind, !kind.isEmpty {
            filter += " AND (d.kind = ? COLLATE NOCASE OR d.role_heading = ? COLLATE NOCASE)"
            args += [kind, kind]
        }

        var results: [JSONObject] = []
        var seen: Set<Int64> = []
        var perPage: [String: Int] = [:]
        func collect(_ sql: String, _ bindings: [String]) throws {
            try scan(sql, bindings) { row in
                let id = sqlite3_column_int64(row, 0)
                let path = string(row, 3)
                guard perPage[path, default: 0] < 2, seen.insert(id).inserted else { return true }
                perPage[path, default: 0] += 1
                let text = string(row, 2)
                let excerpt = String(text.prefix(1_200))
                let role = string(row, 6)
                results.append(["path": path, "heading": string(row, 1), "text": excerpt == text ? excerpt : String(excerpt.dropLast(2)) + " …",
                                "title": string(row, 4), "kind": role.isEmpty ? string(row, 5) : role, "framework": string(row, 7),
                                "platforms": string(row, 8), "deprecated": sqlite3_column_int(row, 9) != 0, "url": string(row, 10)])
                return results.count < limit
            }
        }
        let symbol = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let symbols = Self.symbolArguments(symbol) {
            try collect("""
                SELECT \(columns) FROM docs d JOIN chunks c ON c.doc_id = d.id AND c.ord = 0
                WHERE \(Self.symbolMatch)\(filter)
                ORDER BY d.title != ? COLLATE NOCASE, length(d.title), d.path LIMIT 3
                """, symbols + args + [symbol])
        }
        if results.count == limit { return results }

        var used: Set<Substring> = []
        let terms = query.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")) }
            .filter { $0.count > 1 && !Self.stop.contains($0) && used.insert($0).inserted }
            .prefix(32).map { "\"\($0)\"" }
        guard !terms.isEmpty else { return results }
        var stages = [terms.joined(separator: " ")]
        if (3...8).contains(terms.count) {
            stages += terms.indices.map { omitted in terms.indices.filter { $0 != omitted }.map { terms[$0] }.joined(separator: " ") }
        }
        if terms.count > 1 { stages.append(terms.joined(separator: " OR ")) }
        for match in stages {
            try collect("""
                SELECT \(columns) FROM chunks_fts JOIN chunks c ON c.id = chunks_fts.rowid JOIN docs d ON d.id = c.doc_id
                WHERE chunks_fts MATCH ?\(filter) ORDER BY bm25(chunks_fts, 8.0, 3.0, 1.0), c.id
                """, [match] + args)
            if results.count == limit { break }
        }
        return results
    }

    private static func symbolArguments(_ symbol: String) -> [String]? {
        guard !symbol.isEmpty, !symbol.contains(where: \.isWhitespace), !symbol.contains("/") else { return nil }
        let base = String(symbol.prefix { $0 != "(" })
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return [symbol, base + "(%"]
    }

    func hashes(framework: String) throws -> [String: String] {
        let entries = try rows("SELECT path, sha FROM docs WHERE framework = ?", [framework]) {
            (string($0, 0), string($0, 1))
        }
        return Dictionary(uniqueKeysWithValues: entries)
    }

    func save(_ doc: AppleDoc, sha: String, source: String) throws {
        let fetchedAt = ISO8601DateFormatter().string(from: Date())
        try transaction {
            try run("DELETE FROM docs WHERE path = ?", [doc.path])
            try run("""
                INSERT INTO docs(path, sha, framework, source, title, kind, role_heading, platforms, abstract,
                    deprecated, beta, url, body, fetched_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, [doc.path, sha, doc.framework, source, doc.title, doc.kind, doc.roleHeading, doc.platforms,
                      doc.abstract, doc.deprecated ? "1" : "0", doc.beta ? "1" : "0", doc.url, doc.body, fetchedAt])
            let id = String(sqlite3_last_insert_rowid(db))
            for (index, chunk) in Self.chunks(doc.body).enumerated() {
                try run("INSERT INTO chunks(doc_id, ord, heading, text) VALUES (?,?,?,?)",
                        [id, String(index), chunk.heading, chunk.text])
                try run("INSERT INTO chunks_fts(rowid, title, heading, text) VALUES (?,?,?,?)",
                        [String(sqlite3_last_insert_rowid(db)), doc.title + " " + doc.abstract, chunk.heading, chunk.text])
            }
        }
    }

    func markCrawled(path: String, sha: String) throws {
        try run("UPDATE docs SET source = 'crawl' WHERE path = ? AND sha = ? AND source = 'live'", [path, sha])
    }

    func frameworkList() throws -> JSONObject {
        let frameworks: [JSONObject] = try rows("""
            SELECT name, COALESCE(title, name), COALESCE(pages, 0), indexed_at, last_error FROM frameworks ORDER BY name
            """) { row in
                ["name": string(row, 0), "title": string(row, 1), "pages": sqlite3_column_int64(row, 2),
                 "indexedAt": nullableString(row, 3) as Any? ?? NSNull(), "lastError": nullableString(row, 4) as Any? ?? NSNull()]
            }
        let live = try rows("SELECT framework, count(*) FROM docs WHERE source = 'live' GROUP BY framework") {
            (string($0, 0), sqlite3_column_int64($0, 1))
        }
        return ["frameworks": frameworks, "livePages": Dictionary(uniqueKeysWithValues: live)]
    }

    func staleFramework(before cutoff: Date) throws -> String? {
        try rows("SELECT name FROM frameworks WHERE indexed_at < ? ORDER BY indexed_at, name LIMIT 1",
                 [ISO8601DateFormatter().string(from: cutoff)]) { string($0, 0) }.first
    }

    func recordIndexError(_ framework: String, _ message: String) throws {
        try run("""
            INSERT INTO frameworks(name, last_error) VALUES (?, ?)
            ON CONFLICT(name) DO UPDATE SET last_error = excluded.last_error
            """, [framework, message])
    }

    func finishIndex(_ framework: String, stale: [String: String], failed: Int) throws -> (removed: Int, pages: Int) {
        var removed = 0
        var pages = 0
        try transaction {
            for (path, sha) in stale {
                try run("DELETE FROM docs WHERE path = ? AND sha = ?", [path, sha])
                removed += Int(sqlite3_changes(db))
            }
            let root = try lookup(path: "/documentation/" + framework, symbol: nil)
            pages = try rows("SELECT count(*) FROM docs WHERE framework = ?", [framework]) {
                Int(sqlite3_column_int64($0, 0))
            }.first ?? 0
            try run("""
                INSERT INTO frameworks(name, title, abstract, pages, indexed_at, last_error) VALUES (?,?,?,?,?,?)
                ON CONFLICT(name) DO UPDATE SET title = excluded.title, abstract = excluded.abstract,
                    pages = excluded.pages, indexed_at = excluded.indexed_at, last_error = excluded.last_error
                """, [framework, root?.title ?? framework, root?.abstract, String(pages),
                      ISO8601DateFormatter().string(from: Date()), failed > 0 ? "\(failed) pages failed to fetch" : nil])
        }
        return (removed, pages)
    }

    private func check(_ status: Int32) throws {
        guard status == SQLITE_OK else {
            throw ToolError("Apple documentation cache failed (SQLite code \(status)).")
        }
    }

    private func exec(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func transaction(_ work: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try work()
            try exec("COMMIT")
        } catch {
            if sqlite3_exec(db, "ROLLBACK", nil, nil, nil) != SQLITE_OK {
                Log.warn("Apple documentation cache rollback failed")
            }
            throw error
        }
    }

    private func scan(_ sql: String, _ args: [String?], _ consume: (OpaquePointer) -> Bool) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
        guard let statement else { throw ToolError("Apple documentation cache could not prepare a statement.") }
        for (offset, value) in args.enumerated() {
            let index = Int32(offset + 1)
            if let value {
                try value.withCString { try check(sqlite3_bind_text(statement, index, $0, Int32(value.utf8.count), Self.transient)) }
            } else {
                try check(sqlite3_bind_null(statement, index))
            }
        }
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW else {
                throw ToolError("Apple documentation cache failed (SQLite code \(status)).")
            }
            if !consume(statement) { return }
        }
    }

    private func rows<T>(_ sql: String, _ args: [String?] = [], _ transform: (OpaquePointer) -> T) throws -> [T] {
        var result: [T] = []
        try scan(sql, args) { row in
            result.append(transform(row))
            return true
        }
        return result
    }

    private func run(_ sql: String, _ args: [String?]) throws {
        try scan(sql, args) { _ in false }
    }

    private func nullableString(_ row: OpaquePointer, _ index: Int32) -> String? {
        guard let bytes = sqlite3_column_text(row, index) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, index))), as: UTF8.self)
    }

    private func string(_ row: OpaquePointer, _ index: Int32) -> String {
        nullableString(row, index) ?? ""
    }
}
