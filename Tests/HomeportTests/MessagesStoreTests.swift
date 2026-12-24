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
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, display_name TEXT, chat_identifier TEXT,
              service_name TEXT DEFAULT 'iMessage');
            CREATE TABLE message(ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB,
              date INTEGER, is_from_me INTEGER, handle_id INTEGER, item_type INTEGER DEFAULT 0,
              service TEXT, associated_message_type INTEGER DEFAULT 0, associated_message_guid TEXT,
              associated_message_emoji TEXT, cache_has_attachments INTEGER DEFAULT 0,
              is_sent INTEGER DEFAULT 1, error INTEGER DEFAULT 0, is_read INTEGER DEFAULT 1);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            CREATE TABLE chat_handle_join(chat_id INTEGER, handle_id INTEGER);
            CREATE TABLE attachment(ROWID INTEGER PRIMARY KEY, filename TEXT, transfer_name TEXT,
              mime_type TEXT, total_bytes INTEGER);
            CREATE TABLE message_attachment_join(message_id INTEGER, attachment_id INTEGER);
            INSERT INTO handle VALUES (1, '+15550000001'), (2, '+15550000002');
            INSERT INTO chat(ROWID, display_name, chat_identifier) VALUES (1, '', '+15550000001'), (2, '', '+15550000002');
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

    func testCountMatchesRowsWithoutTheLimit() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        XCTAssertEqual(try MessagesStore.count(db, .init()), 120)
        XCTAssertEqual(try MessagesStore.query(db, .init(limit: 500)).count, 120)
        XCTAssertEqual(try MessagesStore.count(db, .init(handle: "0000002")), 40)
        XCTAssertEqual(try MessagesStore.query(db, .init(handle: "0000002", limit: 500)).count, 40)
    }

    func testCountPreservesChatMultiplicityForEveryFilter() throws {
        try exec("""
            INSERT INTO chat_message_join VALUES (2, 119), (999, 119), (2, 500);
            DELETE FROM chat_message_join WHERE message_id = 118;
            UPDATE message SET handle_id = 999 WHERE ROWID = 117;
            """)
        let db = try reader(); defer { sqlite3_close(db) }
        let since = try XCTUnwrap(MessagesStore.query(db, .init(search: "hello 115")).first).date
        let cases: [(String, MessagesStore.Filter, Int)] = [
            ("no filter", .init(), 122),
            ("handle", .init(handle: "0000001"), 82),
            ("search", .init(search: "hello 11"), 13),
            ("since", .init(since: since), 8),
            ("since days", .init(sinceDays: 1), 122),
            ("later cutoff", .init(sinceDays: 1, since: since), 8),
            ("chat row", .init(chat: "2"), 41),
            ("chat identifier", .init(chat: "+15550000002"), 41),
            ("missing chat", .init(chat: "999"), 0),
            ("combined", .init(handle: "0000001", search: "hello 119", chat: "2"), 1),
            ("empty filters", .init(handle: "", search: "", chat: ""), 122),
            ("no matches", .init(search: "absent"), 0)
        ]
        for (label, filter, expected) in cases {
            var unbounded = filter
            unbounded.limit = 500
            let rows = try MessagesStore.query(db, unbounded)
            XCTAssertEqual(rows.count, expected, label)
            XCTAssertEqual(try MessagesStore.count(db, filter), rows.count, label)
        }
        XCTAssertEqual(try MessagesStore.query(db, .init(search: "hello 119")).map(\.rowId), [119, 119, 119])
    }

    func testLimitAndNewestFirst() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        let page = try MessagesStore.query(db, .init(limit: 5))
        XCTAssertEqual(page.map(\.rowId), [120, 119, 118, 117, 116])
        XCTAssertEqual(page.first?.text, "hello 120")
    }

    func testChatsPreserveSummariesAndSince() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let raw = MessagesStore.rawDate(base)
        try exec("""
            UPDATE message SET date = \(raw) + ROWID * 1000000000;
            UPDATE message SET is_read = 0 WHERE ROWID IN (1, 2, 3, 4, 119, 120, 500);
            UPDATE message SET is_from_me = 1 WHERE ROWID = 119;
            INSERT INTO chat(ROWID, display_name, chat_identifier, service_name) VALUES
              (3, 'Synthetic group', 'chat-group', 'SMS'),
              (4, 'Rename only', 'chat-rename', 'iMessage'),
              (5, 'Empty', 'chat-empty', 'iMessage'),
              (6, '', 'chat-null-date', NULL);
            INSERT INTO chat_handle_join VALUES (3, 1), (3, 2);
            INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, is_read, cache_has_attachments)
            VALUES (201, 'group-first', 'group first', \(raw + 200_000_000_000), 0, 1, 0, 0),
                   (202, 'group-last', NULL, \(raw + 201_000_000_000), 1, 999, 0, 1),
                   (203, 'null-date', 'undated', NULL, 0, 1, 0, 0);
            INSERT INTO chat_message_join VALUES (3, 201), (3, 201), (3, 202), (6, 203),
              (1, 500), (4, 500), (999, 201);
            """)
        let db = try reader(); defer { sqlite3_close(db) }
        let expected: [MessagesStore.Chat] = [
            .init(rowId: 3, identifier: "chat-group", displayName: "Synthetic group", service: "SMS",
                  participants: ["+15550000001", "+15550000002"], lastDate: base.addingTimeInterval(201),
                  lastText: "", lastFromMe: true, lastHandle: nil, lastHasAttachments: true,
                  unread: 2, messageCount: 3),
            .init(rowId: 2, identifier: "+15550000002", displayName: nil, service: "iMessage",
                  participants: ["+15550000002"], lastDate: base.addingTimeInterval(120),
                  lastText: "hello 120", lastFromMe: false, lastHandle: "+15550000002", lastHasAttachments: false,
                  unread: 2, messageCount: 40),
            .init(rowId: 1, identifier: "+15550000001", displayName: nil, service: "iMessage",
                  participants: ["+15550000001"], lastDate: base.addingTimeInterval(119),
                  lastText: "hello 119", lastFromMe: true, lastHandle: "+15550000001", lastHasAttachments: false,
                  unread: 3, messageCount: 80)
        ]
        let chats = try MessagesStore.chats(db, limit: 50, since: nil)
        XCTAssertEqual(chats.map(\.rowId), expected.map(\.rowId))
        for (actual, wanted) in zip(chats, expected) {
            XCTAssertEqual(actual.identifier, wanted.identifier)
            XCTAssertEqual(actual.displayName, wanted.displayName)
            XCTAssertEqual(actual.service, wanted.service)
            XCTAssertEqual(actual.participants, wanted.participants)
            XCTAssertEqual(actual.lastDate, wanted.lastDate)
            XCTAssertEqual(actual.lastText, wanted.lastText)
            XCTAssertEqual(actual.lastFromMe, wanted.lastFromMe)
            XCTAssertEqual(actual.lastHandle, wanted.lastHandle)
            XCTAssertEqual(actual.lastHasAttachments, wanted.lastHasAttachments)
            XCTAssertEqual(actual.unread, wanted.unread)
            XCTAssertEqual(actual.messageCount, wanted.messageCount)
        }
        XCTAssertEqual(try MessagesStore.chats(db, limit: 50, since: base.addingTimeInterval(120)).map(\.rowId), [3, 2])
        XCTAssertEqual(try MessagesStore.chats(db, limit: 50, since: base.addingTimeInterval(121)).map(\.rowId), [3])
        XCTAssertTrue(try MessagesStore.chats(db, limit: 50, since: base.addingTimeInterval(202)).isEmpty)
        XCTAssertEqual(try MessagesStore.chats(db, limit: 0, since: nil).map(\.rowId), [3])
        XCTAssertEqual(try MessagesStore.chats(db, limit: 1, since: base.addingTimeInterval(120)).map(\.rowId), [3])
    }

    /// Messages.app's latest writes sit in the WAL until a checkpoint; reading
    /// in place must still see them, and keep seeing new ones on the same
    /// connection (the delivery check polls on one connection).
    func testSeesUncheckpointedWritesOnTheSameConnection() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        XCTAssertEqual(try MessagesStore.count(db, .init()), 120)
        try exec("""
            INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, service)
            VALUES (121, 'g121', 'new', 9223372036854775000, 1, 1, 'iMessage');
            INSERT INTO chat_message_join VALUES (1, 121);
            """)
        XCTAssertEqual(try MessagesStore.count(db, .init()), 121)
        XCTAssertEqual(try MessagesStore.query(db, .init(limit: 1)).first?.text, "new")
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
        XCTAssertEqual(try MessagesStore.count(db, .init()), 120)
    }

    func testOpenFailsCleanlyOnSomethingThatIsNotChatDB() throws {
        let other = dir.appendingPathComponent("not-chat.db")
        try Data("not a database".utf8).write(to: other)
        XCTAssertNil(MessagesStore.openReadOnly(other))
        XCTAssertNil(MessagesStore.openReadOnly(dir.appendingPathComponent("missing.db")))
    }

    func testSearchSinceAndChatFilters() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        XCTAssertEqual(try MessagesStore.count(db, .init(search: "hello 11")), 11, "11, 110...119")
        XCTAssertEqual(try MessagesStore.query(db, .init(search: "hello 120", limit: 5)).map(\.rowId), [120])
        // `since` is an instant; rows are one second apart ending now.
        XCTAssertEqual(try MessagesStore.count(db, .init(since: Date().addingTimeInterval(-10.9))), 11)
        XCTAssertEqual(try MessagesStore.count(db, .init(chat: "2")), 40)
        XCTAssertEqual(try MessagesStore.count(db, .init(chat: "+15550000002")), 40)
        XCTAssertEqual(try MessagesStore.count(db, .init(handle: "0000002", search: "hello 12")), 2, "12 and 120 are both handle 2's")
    }

    func testAttachmentsListTheFilesOfOneMessage() throws {
        let db = try reader(); defer { sqlite3_close(db) }
        try exec("""
            UPDATE message SET cache_has_attachments = 1 WHERE ROWID = 7;
            INSERT INTO attachment VALUES (1, '~/Library/Messages/Attachments/ab/IMG_0001.heic', 'IMG_0001.heic', 'image/heic', 2048);
            INSERT INTO message_attachment_join VALUES (7, 1);
            """)
        let files = MessagesStore.attachments(db, messageId: 7)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?.name, "IMG_0001.heic")
        XCTAssertEqual(files.first?.mimeType, "image/heic")
        XCTAssertEqual(files.first?.bytes, 2048)
        XCTAssertTrue(MessagesStore.attachments(db, messageId: 8).isEmpty)
    }

    // MARK: - Pictures

    /// Message 7 is from +15550000001 and carries a video, two pictures and a
    /// link out of the attachments folder; message 9, from +15550000002, one picture.
    private func addPictures() throws {
        let folder = MessagesStore.attachmentsFolder(home: dir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try testPicture(80, 40).write(to: folder.appendingPathComponent("one.png"))
        try testPicture(90, 45, type: "public.jpeg").write(to: folder.appendingPathComponent("two.jpg"))
        try testPicture().write(to: dir.appendingPathComponent("elsewhere.png"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.png"),
                                                   withDestinationURL: dir.appendingPathComponent("elsewhere.png"))
        let base = "~/Library/Messages/Attachments"
        try exec("""
            INSERT INTO attachment VALUES
              (1, '\(base)/clip.mov', 'clip.mov', 'video/quicktime', 9),
              (2, '\(base)/one.png', 'one.png', 'image/png', 9),
              (3, '\(base)/two.jpg', 'two.jpg', NULL, 9),
              (4, '\(base)/link.png', 'link.png', 'image/png', 9),
              (5, '~/elsewhere.png', 'elsewhere.png', 'image/png', 9),
              (6, '\(base)/offloaded.heic', 'offloaded.heic', 'image/heic', 9);
            INSERT INTO message_attachment_join VALUES (7, 1), (7, 2), (7, 3), (7, 4), (7, 5), (7, 6), (9, 2);
            """)
    }

    private func picture(_ id: Int, _ number: Int = 1, _ policy: Auth.MessagesRead = .full) throws -> ImageResult {
        let db = try reader(); defer { sqlite3_close(db) }
        return try MessageTools.picture(db, messageId: id, number: number, policy: policy, home: dir)
    }

    private func refusal(_ id: Int, _ number: Int = 1, _ policy: Auth.MessagesRead = .full) -> String {
        do { let json = try picture(id, number, policy).json; return "no error: \(json)" } catch { return (error as? ToolError)?.message ?? "\(error)" }
    }

    func testAPictureIsChosenByMessageAndNumber() throws {
        try addPictures()
        let first = try picture(7)
        XCTAssertEqual(first.json.string("name"), "one.png", "the video before it is not a picture")
        XCTAssertEqual(first.json.int("pictures"), 5)
        XCTAssertEqual([first.json.int("width"), first.json.int("height")], [80, 40])
        XCTAssertEqual(try picture(7, 2).json.string("name"), "two.jpg", "a type missing from the database comes from the name")
        XCTAssertTrue(refusal(7, 6).contains("no number 6"))
        XCTAssertTrue(refusal(7, .min).contains("no number"))
        XCTAssertTrue(refusal(8).contains("has no picture"))
        XCTAssertTrue(refusal(99999).contains("No message"))
        XCTAssertTrue(refusal(500).contains("No message"), "a group rename is not a message")
    }

    func testPicturesFollowTheReadPolicyLikeText() throws {
        try addPictures()
        let enrolled = Auth.MessagesRead(mode: .heartbeat, fullReadHandles: ["+15550000001"])
        XCTAssertEqual(try picture(7, 1, enrolled).json.string("name"), "one.png")
        XCTAssertTrue(refusal(9, 1, enrolled).contains("withheld by policy"), "one enrolled person opens nobody else")
        XCTAssertTrue(refusal(7, 1, .heartbeat).contains("withheld by policy"))
        XCTAssertTrue(refusal(7, 1, Auth.MessagesRead(mode: .off, fullReadHandles: ["+15550000001"])).contains("withheld by policy"))
        XCTAssertEqual(refusal(8, 1, .heartbeat), refusal(7, 1, .heartbeat), "whether there is a picture is withheld too")
    }

    func testOnlyMessagesOwnFolderIsOpened() throws {
        try addPictures()
        XCTAssertTrue(refusal(7, 3).contains("outside Messages' attachments folder"), "a symlink out")
        XCTAssertTrue(refusal(7, 4).contains("outside Messages' attachments folder"), "a path elsewhere")
        XCTAssertTrue(refusal(7, 5).contains("is not on this Mac"))
    }

    func testABatchOrJobKeepsThePolicyAndReturnsNoPicture() throws {
        try addPictures()
        let enrolled = Auth.MessagesRead(mode: .heartbeat, fullReadHandles: ["+15550000001"])
        let tool = Tool(name: "messages_picture", description: "Test", inputSchema: Schema.object(["id": Schema.integer("")])) { args in
            try self.picture(args.int("id") ?? 0, 1, enrolled)
        }
        let server = MCPServer(tools: [tool] + BridgeTools.all)
        func call(_ name: String, _ args: JSONObject) throws -> [JSONObject] {
            var out: JSONObject?
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                           "params": ["name": name, "arguments": args] as JSONObject]) { out = $0 }
            return try XCTUnwrap(out?.object("result")?["content"] as? [JSONObject])
        }
        XCTAssertEqual(try call("messages_picture", ["id": 7]).last?.string("type"), "image")

        let batch = try call("bridge_batch", ["calls": [["tool": "messages_picture", "arguments": ["id": 7]],
                                                        ["tool": "messages_picture", "arguments": ["id": 9]]] as [JSONObject]])
        XCTAssertEqual(batch.count, 1, "no image block")
        let results = try XCTUnwrap(testPayload(batch[0].string("text") ?? "")?["results"] as? [JSONObject])
        XCTAssertTrue(results[0].string("result")?.contains("The image was left out") == true)
        XCTAssertTrue(results[1].string("result")?.contains("withheld by policy") == true)

        let started = testPayload(try call("bridge_job", ["action": "start", "tool": "messages_picture",
                                                          "arguments": ["id": 9]])[0].string("text") ?? "")
        let id = try XCTUnwrap(started?.string("jobId"))
        let job = try call("bridge_job", ["action": "result", "jobId": id, "waitSeconds": 10])
        XCTAssertEqual(job.count, 1)
        XCTAssertTrue(job[0].string("text")?.contains("withheld by policy") == true, "\(job)")
    }

    func testWhereClauseBindsEveryTextValueInOrder() {
        let (sql, binds) = MessagesStore.whereClause(.init(handle: "555", search: "hi", chat: "chat1"))
        XCTAssertEqual(binds, ["%555%", "%hi%", "chat1"])
        XCTAssertTrue(sql.contains("h.id LIKE ?1"))
        XCTAssertTrue(sql.contains("m.text LIKE ?2"))
        XCTAssertTrue(sql.contains("c.chat_identifier = ?3"))
        XCTAssertTrue(sql.hasPrefix("WHERE m.item_type = 0"))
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
