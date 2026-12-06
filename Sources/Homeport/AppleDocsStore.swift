import Foundation
import SQLite3

final class AppleDocsStore {
    static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/homeport/appledocs.sqlite")
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let columns = "path, title, kind, framework, platforms, abstract, deprecated, beta, url, body, sha, fetchedAt"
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
        try prepareCache()
    }

    deinit { sqlite3_close(db) }

    private func prepareCache() throws {
        func hasLegacyIndex() throws -> Bool {
            try statement("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'docs'") {
                let status = sqlite3_step($0)
                if status == SQLITE_ROW { return true }
                try check(status, expecting: SQLITE_DONE)
                return false
            }
        }

        try exec("""
            CREATE TABLE IF NOT EXISTS pages(
              path TEXT PRIMARY KEY NOT NULL, title TEXT, kind TEXT, framework TEXT, platforms TEXT, abstract TEXT,
              deprecated INTEGER, beta INTEGER, url TEXT, body TEXT, sha TEXT, fetchedAt TEXT NOT NULL);
            """)
        guard try hasLegacyIndex() else { return }
        try exec("BEGIN IMMEDIATE")
        do {
            // Preserve only pages people fetched live. Another process may have migrated while we waited.
            if try hasLegacyIndex() {
                try exec("""
                    INSERT OR IGNORE INTO pages(\(Self.columns))
                        SELECT path, title, kind, framework, platforms, abstract, deprecated, beta, url, body, sha, fetched_at
                        FROM docs WHERE source = 'live';
                    DROP TABLE IF EXISTS chunks;
                    DROP TABLE IF EXISTS chunks_fts;
                    DROP TABLE docs;
                    DROP TABLE IF EXISTS frameworks;
                    """)
            }
            try exec("COMMIT")
        } catch {
            if sqlite3_exec(db, "ROLLBACK", nil, nil, nil) != SQLITE_OK {
                Log.warn("Apple documentation cache rollback failed")
            }
            throw error
        }
    }

    func lookup(path: String) throws -> (doc: AppleDoc, fetchedAt: String)? {
        try statement("""
            SELECT title, kind, platforms, abstract, deprecated, beta, body, fetchedAt FROM pages WHERE path = ?
            """, [path]) { row in
                let status = sqlite3_step(row)
                if status == SQLITE_DONE { return nil }
                try check(status, expecting: SQLITE_ROW)
                let doc = AppleDoc(path: path, title: string(row, 0), kind: string(row, 1),
                                   platforms: string(row, 2), abstract: string(row, 3),
                                   deprecated: sqlite3_column_int(row, 4) != 0, beta: sqlite3_column_int(row, 5) != 0,
                                   body: string(row, 6))
                return (doc, string(row, 7))
            }
    }

    @discardableResult
    func save(_ doc: AppleDoc, sha: String, fetchedAt: Date = Date()) throws -> String {
        let stamp = ISO8601DateFormatter().string(from: fetchedAt)
        try statement("""
            INSERT INTO pages(\(Self.columns)) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(path) DO UPDATE SET title = excluded.title, kind = excluded.kind, framework = excluded.framework,
                platforms = excluded.platforms, abstract = excluded.abstract, deprecated = excluded.deprecated, beta = excluded.beta,
                url = excluded.url, body = excluded.body, sha = excluded.sha, fetchedAt = excluded.fetchedAt
            """, [doc.path, doc.title, doc.kind, doc.framework, doc.platforms, doc.abstract, doc.deprecated ? "1" : "0",
                  doc.beta ? "1" : "0", doc.url, doc.body, sha, stamp]) {
                try check(sqlite3_step($0), expecting: SQLITE_DONE)
            }
        return stamp
    }

    func remove(path: String) throws {
        try statement("DELETE FROM pages WHERE path = ?", [path]) {
            try check(sqlite3_step($0), expecting: SQLITE_DONE)
        }
    }

    private func check(_ status: Int32, expecting expected: Int32 = SQLITE_OK) throws {
        guard status == expected else {
            throw ToolError("Apple documentation cache failed (SQLite code \(status)).")
        }
    }

    private func exec(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func statement<T>(_ sql: String, _ args: [String] = [], _ body: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        defer { sqlite3_finalize(prepared) }
        try check(sqlite3_prepare_v2(db, sql, -1, &prepared, nil))
        guard let prepared else { throw ToolError("Apple documentation cache could not prepare a statement.") }
        for (offset, value) in args.enumerated() {
            try value.withCString {
                try check(sqlite3_bind_text(prepared, Int32(offset + 1), $0, Int32(value.utf8.count), Self.transient))
            }
        }
        return try body(prepared)
    }

    private func string(_ row: OpaquePointer, _ index: Int32) -> String {
        guard let bytes = sqlite3_column_text(row, index) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, index))), as: UTF8.self)
    }
}
