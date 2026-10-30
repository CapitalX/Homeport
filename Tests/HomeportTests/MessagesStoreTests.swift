import SQLite3
import XCTest
@testable import Homeport

/// The Messages store reads chat.db in place through one read-only connection.
/// These run against a small fake chat.db with the same tables.
final class MessagesStoreTests: XCTestCase {

    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("chat.db") }
    /// Stands in for Messages.app: an open writer in WAL mode.
    private var writer: OpaquePointer?

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("msgs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(sqlite3_open(url.path, &writer), SQLITE_OK)
        try exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, display_name TEXT, chat_identifier TEXT);
            CREATE TABLE message(ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB,
              date INTEGER, is_from_me INTEGER, handle_id INTEGER, item_type INTEGER DEFAULT 0,
              service TEXT, associated_message_type INTEGER DEFAULT 0, associated_message_guid TEXT,
              associated_message_emoji TEXT, cache_has_attachments INTEGER DEFAULT 0,
              is_sent INTEGER DEFAULT 1, error INTEGER DEFAULT 0);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            CREATE TABLE chat_handle_join(chat_id INTEGER, handle_id INTEGER);
            INSERT INTO handle VALUES (1, '+15550000001'), (2, '+15550000002');
            INSERT INTO chat VALUES (1, '', '+15550000001'), (2, '', '+15550000002');
            INSERT INTO chat_handle_join VALUES (1, 1), (2, 2);
            """)
        let now = Int64((Date().timeIntervalSince1970 - 978_307_200) * 1_000_000_000)
        for i in 1...120 {
            let handle = i % 3 == 0 ? 2 : 1
            try exec("""
                INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, service)
                VALUES (\(i), 'g\(i)', 'hello \(i)', \(now - Int64(120 - i) * 1_000_000_000), 0, \(handle), 'iMessage');
                INSERT INTO chat_message_join VALUES (\(handle), \(i));
                """)
        }
        // Not a plain message (a group rename): never returned or counted.
        try exec("INSERT INTO message(ROWID, guid, item_type, date, handle_id) VALUES (500, 'r', 2, \(now), 1);")
    }

    override func tearDownWithError() throws {
        sqlite3_close(writer)
        try? FileManager.default.removeItem(at: dir)
    }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(writer, sql, nil, nil, &err) == SQLITE_OK else {
            defer { sqlite3_free(err) }
            throw ToolError(err.map { String(cString: $0) } ?? "sqlite error")
        }
    }

    private func reader() throws -> OpaquePointer {
        try XCTUnwrap(MessagesStore.openReadOnly(url))
    }

    func testReplyThreadsExcludeGroupsReactionsSystemRowsAndSMS() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        let threads = try MessagesStore.recentDirectThreads(db, sinceDays: 7, perThread: 2)
        XCTAssertEqual(threads.count, 2)
        XCTAssertTrue(threads.allSatisfy { $0.messages.count == 2 })
        XCTAssertEqual(threads.first { $0.handle == "+15550000002" }?.last.rowId, 120)
        try exec("""
            UPDATE message SET associated_message_type = 2000 WHERE ROWID = 120;
            UPDATE message SET service = 'SMS' WHERE ROWID = 117;
            UPDATE message SET item_type = 2 WHERE ROWID = 114;
            INSERT INTO chat_handle_join VALUES (1, 2);
            """)
        let filtered = try MessagesStore.recentDirectThreads(db, sinceDays: 7, perThread: 2)
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered[0].handle, "+15550000002")
        XCTAssertEqual(filtered[0].messages.map(\.rowId), [111, 108])
        try exec("UPDATE message SET date = 0")
        XCTAssertTrue(try MessagesStore.recentDirectThreads(db, sinceDays: 7).isEmpty)
    }

    func testCountMatchesRowsWithoutTheLimit() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        XCTAssertEqual(try MessagesStore.count(db, handle: nil, sinceDays: nil), 120)
        XCTAssertEqual(try MessagesStore.query(db, handle: nil, sinceDays: nil, limit: 500).count, 120)
        XCTAssertEqual(try MessagesStore.count(db, handle: "0000002", sinceDays: nil), 40)
        XCTAssertEqual(try MessagesStore.query(db, handle: "0000002", sinceDays: nil, limit: 500).count, 40)
    }

    func testLimitAndNewestFirst() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        let page = try MessagesStore.query(db, handle: nil, sinceDays: nil, limit: 5)
        XCTAssertEqual(page.map(\.rowId), [120, 119, 118, 117, 116])
        XCTAssertEqual(page.first?.text, "hello 120")
    }

    /// Messages.app's latest writes sit in the WAL until a checkpoint; reading
    /// in place must still see them, and keep seeing new ones on the same
    /// connection (the delivery check polls on one connection).
    func testSeesUncheckpointedWritesOnTheSameConnection() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        XCTAssertEqual(try MessagesStore.count(db, handle: nil, sinceDays: nil), 120)
        try exec("""
            INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, service)
            VALUES (121, 'g121', 'new', 9223372036854775000, 1, 1, 'iMessage');
            INSERT INTO chat_message_join VALUES (1, 121);
            """)
        XCTAssertEqual(try MessagesStore.count(db, handle: nil, sinceDays: nil), 121)
        XCTAssertEqual(try MessagesStore.query(db, handle: nil, sinceDays: nil, limit: 1).first?.text, "new")
    }

    func testLatestOutgoingPicksTheNewestSentRowInThatChat() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        XCTAssertNil(MessagesStore.latestOutgoing(db, to: "+15550000001"), "nothing sent yet")
        try exec("""
            INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, is_sent, error)
            VALUES (201, 'o1', 'a', 9000000000000000000, 1, 1, 1, 0),
                   (202, 'o2', 'b', 9000000000000000001, 1, 1, 0, 22),
                   (203, 'o3', 'c', 9000000000000000002, 1, 2, 1, 0);
            INSERT INTO chat_message_join VALUES (1, 201), (1, 202), (2, 203);
            """)
        let row = try XCTUnwrap(MessagesStore.latestOutgoing(db, to: "+15550000001"))
        XCTAssertFalse(row.isSent)
        XCTAssertEqual(row.error, 22)
        XCTAssertNil(MessagesStore.latestOutgoing(db, to: "+15559999999"))
    }

    func testReaderCannotWrite() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM message", nil, nil, nil), SQLITE_READONLY)
        XCTAssertEqual(try MessagesStore.count(db, handle: nil, sinceDays: nil), 120)
    }

    func testOpenFailsCleanlyOnSomethingThatIsNotChatDB() throws {
        let other = dir.appendingPathComponent("not-chat.db")
        try Data("not a database".utf8).write(to: other)
        XCTAssertNil(MessagesStore.openReadOnly(other))
        XCTAssertNil(MessagesStore.openReadOnly(dir.appendingPathComponent("missing.db")))
    }

    func testDecodesTypedstreamBody() {
        let text = "hi from the archive"
        var blob = Data([0x04, 0x0b]) + Data("streamtyped".utf8) + Data([0x81, 0xe8, 0x03])
        blob += Data("NSString".utf8) + Data([0x01, 0x94, 0x84, 0x01, 0x2B, UInt8(text.utf8.count)])
        blob += Data(text.utf8) + Data([0x86, 0x84])
        XCTAssertEqual(MessagesStore.decodeAttributedBody(blob), text)
        // A slice whose indices don't start at 0 must decode the same.
        let padded = Data([0, 0, 0]) + blob
        XCTAssertEqual(MessagesStore.decodeAttributedBody(padded.dropFirst(3)), text)
        XCTAssertNil(MessagesStore.decodeAttributedBody(Data("no marker here".utf8)))
    }
}
