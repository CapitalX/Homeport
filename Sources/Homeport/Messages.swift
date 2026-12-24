import Foundation
import SQLite3

/// One iMessage/SMS as we care about it.
struct ChatMessage {
    let rowId: Int
    let guid: String
    let text: String
    let date: Date
    let isFromMe: Bool
    let handle: String?      // the counterparty's phone/email
    let chatName: String?    // display name of the conversation
    let service: String?     // iMessage | SMS
    /// Participants of a group chat. Empty for a one-to-one thread.
    let participants: [String]
    /// True when the row carries an attachment (photo, sticker, file). Such a
    /// message often has no text at all, which would otherwise be
    /// indistinguishable from an empty message.
    let hasAttachments: Bool
    /// A tapback: "liked", "loved", "removed-liked", or a literal emoji.
    /// nil for an ordinary message.
    let reaction: String?
    /// GUID of the message this tapback is attached to.
    let reactionTo: String?
}

/// Tapbacks are not separate objects in `chat.db` — they are message rows whose
/// `associated_message_type` is non-zero and whose `associated_message_guid`
/// points at the message being reacted to. Apple also writes a rendered
/// pseudo-body (`Liked "the original text"`), which is what a naive reader
/// surfaces: it duplicates the original message and gives a model no way to tell
/// "someone reacted to X" apart from "someone said X". Decoding the type instead
/// lets a caller attach the reaction to the message it belongs to.
enum Tapback {
    static func describe(type: Int, emoji: String?) -> String? {
        if type == 0 { return nil }
        if let emoji, !emoji.isEmpty {
            // 3000-range is always a removal, including for custom emoji.
            return type >= 3000 ? "removed-\(emoji)" : emoji
        }
        // Order verified against Apple's own rendered pseudo-body: a row with
        // associated_message_type 2001 renders as `Liked "..."`, so 2000 is
        // loved and 2001 is liked, not the other way round.
        let names = [0: "loved", 1: "liked", 2: "disliked",
                     3: "laughed", 4: "emphasized", 5: "questioned"]
        if (2000...2005).contains(type) { return names[type - 2000] }
        if (3000...3005).contains(type) { return names[type - 3000].map { "removed-\($0)" } }
        return "reaction-\(type)"
    }

    /// `associated_message_guid` is prefixed in some rows ("p:0/<guid>",
    /// "bp:<guid>"), so the bare GUID has to be recovered to match a message.
    static func targetGUID(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if let slash = raw.lastIndex(of: "/") { return String(raw[raw.index(after: slash)...]) }
        if let colon = raw.lastIndex(of: ":") { return String(raw[raw.index(after: colon)...]) }
        return raw
    }
}

/// Read-only access to the Messages library.
///
/// `chat.db` can run to hundreds of MB, actively written by Messages.app and
/// synced by CloudKit. It is opened in place with a read-only SQLite URI
/// (`mode=ro`): this connection can never write, and in WAL mode a reader
/// neither blocks Messages.app's writes nor is blocked by them, while still
/// seeing the latest committed rows. Each call opens ONE connection and runs
/// every statement on it. (It used to copy the db and sidecars for every
/// statement: twice per query, up to 15 times per delivery check.)
///
/// If the in-place open fails, it falls back to one copy per call.
///
/// Requires Full Disk Access.
enum MessagesStore {

    /// Core Data / Messages store timestamps as NANOseconds since 2001-01-01 on
    /// modern macOS. Note this differs from Voice Memos, which uses SECONDS
    /// against the same epoch -- mixing them up yields dates in the far future.
    private static let appleEpoch: TimeInterval = 978_307_200
    private static let nanosecondThreshold: Int64 = 1_000_000_000_000

    static var dbURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Messages/chat.db")
    }

    /// Where Messages keeps the files people sent, received ones and copies of sent ones alike.
    static func attachmentsFolder(home: URL = FilesPolicy.home) -> URL {
        home.appendingPathComponent("Library/Messages/Attachments")
    }

    /// Run `body` against one read-only connection to chat.db.
    static func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try ensureReadable()
        if let db = openReadOnly(dbURL) {
            defer { sqlite3_close(db) }
            return try body(db)
        }
        return try withCopy(body)
    }

    static func openReadOnly(_ url: URL) -> OpaquePointer? {
        var db: OpaquePointer?
        let uri = "file:" + (url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path)
            + "?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db else {
            sqlite3_close(db)
            return nil
        }
        // Messages.app may hold a write lock for a moment; wait instead of failing.
        sqlite3_busy_timeout(db, 2000)
        // Opening is lazy: make sure the schema is actually readable here.
        guard sqlite3_exec(db, "SELECT 1 FROM message LIMIT 1", nil, nil, nil) == SQLITE_OK else {
            Log.warn("messages: in-place read-only open failed (code=\(sqlite3_errcode(db))); copying")
            sqlite3_close(db)
            return nil
        }
        return db
    }

    /// The old way, kept as a fallback: copy the db with its `-wal`/`-shm`
    /// sidecars (which hold recent writes) and read the copy.
    private static func withCopy<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("homeport-msg-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        for suffix in ["", "-wal", "-shm"] {
            let src = URL(fileURLWithPath: dbURL.path + suffix)
            guard FileManager.default.fileExists(atPath: src.path) else { continue }
            do {
                try FileManager.default.copyItem(
                    at: src, to: temp.appendingPathComponent(dbURL.lastPathComponent + suffix))
            } catch {
                throw ToolError(
                    "Could not copy the Messages database (\(error.localizedDescription)). " +
                    "This usually means Full Disk Access is not granted to Homeport.app.")
            }
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(temp.appendingPathComponent(dbURL.lastPathComponent).path,
                              &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw ToolError("Could not open a copy of chat.db.")
        }
        defer { sqlite3_close(db) }
        return try body(db)
    }

    static func ensureReadable() throws {
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            throw ToolError("Messages database not found at \(dbURL.path). Is Messages set up on this Mac?")
        }
        guard FileManager.default.isReadableFile(atPath: dbURL.path) else {
            throw ToolError(
                "Cannot read the Messages database. Grant Full Disk Access to " +
                "Homeport.app in System Settings > Privacy & Security > Full Disk Access.")
        }
    }

    private static func date(fromRaw raw: Int64) -> Date {
        // Older rows are in seconds; current ones in nanoseconds. Decide per row
        // rather than assuming, so an old thread does not land in 1970.
        let seconds = raw > nanosecondThreshold ? Double(raw) / 1_000_000_000 : Double(raw)
        return Date(timeIntervalSince1970: seconds + appleEpoch)
    }

    /// What a read asks for. Every field is optional; `limit` is clamped to 1...500.
    struct Filter {
        var rowId: Int?
        var handle: String?
        var sinceDays: Int?
        var since: Date?
        var search: String?
        var chat: String?
        var limit = 50
    }

    /// One attachment row, path as Messages stores it (under ~/Library/Messages).
    struct Attachment {
        let path: String?
        let name: String?
        let mimeType: String?
        let bytes: Int
    }

    /// One conversation, for `messages_chats`.
    struct Chat {
        let rowId: Int
        let identifier: String
        let displayName: String?
        let service: String?
        let participants: [String]
        let lastDate: Date?
        let lastText: String
        let lastFromMe: Bool
        let lastHandle: String?
        let lastHasAttachments: Bool
        let unread: Int
        let messageCount: Int
    }

    /// Query recent messages plus the total number of rows matching the same
    /// filters ignoring `limit`. The total is reported so a caller can tell
    /// "these are all of them" from "these are the first N" -- silently
    /// returning a capped page is how a model concludes nobody mentioned
    /// something when the evidence was simply cut off.
    static func query(_ filter: Filter, attachments: Bool = false)
        throws -> (messages: [ChatMessage], total: Int, attachments: [Int: [Attachment]]) {
        try withDatabase { db in
            let messages = try query(db, filter)
            let total = (try? count(db, filter)) ?? messages.count
            var files: [Int: [Attachment]] = [:]
            if attachments {
                for m in messages where m.hasAttachments { files[m.rowId] = self.attachments(db, messageId: m.rowId) }
            }
            return (messages, total, files)
        }
    }

    private static let joins = """
        FROM message m
        LEFT JOIN handle h ON m.handle_id = h.ROWID
        LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        LEFT JOIN chat c ON c.ROWID = cmj.chat_id
        """

    /// Core Data nanoseconds since 2001 for a wall-clock instant.
    static func rawDate(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 - appleEpoch) * 1_000_000_000)
    }

    /// The WHERE clause and the text values to bind, in order.
    static func whereClause(_ f: Filter) -> (sql: String, binds: [String]) {
        var conditions: [String] = ["m.item_type = 0"]  // plain messages, not joins/renames
        var binds: [String] = []
        if let rowId = f.rowId { conditions.append("m.ROWID = \(rowId)") }
        if let handle = f.handle, !handle.isEmpty {
            binds.append("%\(handle)%")
            conditions.append("(h.id LIKE ?\(binds.count))")
        }
        var cutoff: Date?
        if let sinceDays = f.sinceDays { cutoff = Date().addingTimeInterval(-Double(sinceDays) * 86_400) }
        if let since = f.since, cutoff.map({ since > $0 }) ?? true { cutoff = since }
        if let cutoff { conditions.append("m.date >= \(rawDate(cutoff))") }
        if let search = f.search, !search.isEmpty {
            // `text` only: rows whose body lives solely in attributedBody are
            // not searchable by SQL, which the tool description says.
            binds.append("%\(search)%")
            conditions.append("(m.text LIKE ?\(binds.count))")
        }
        if let chat = f.chat, !chat.isEmpty {
            // Digits only: Int("+15550000002") parses, and that is a handle.
            if chat.allSatisfy(\.isNumber), let row = Int(chat) {
                conditions.append("c.ROWID = \(row)")
            } else {
                binds.append(chat)
                conditions.append("c.chat_identifier = ?\(binds.count)")
            }
        }
        return ("WHERE " + conditions.joined(separator: " AND "), binds)
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String, binds: [String]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ToolError("Could not query chat.db: \(String(cString: sqlite3_errmsg(db)))")
        }
        for (index, value) in binds.enumerated() {
            sqlite3_bind_text(stmt, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        return stmt
    }

    /// Same rows as `query` would return without a limit, counted in SQLite
    /// instead of decoded one by one.
    static func count(_ db: OpaquePointer, _ filter: Filter) throws -> Int {
        let (clause, binds) = whereClause(filter)
        var countJoins = "FROM message m"
        if clause.contains("h.") { countJoins += " LEFT JOIN handle h ON m.handle_id = h.ROWID" }
        // Keep the multiplicity of messages in several chats, just like query.
        countJoins += " LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID"
        if clause.contains("c.") { countJoins += " LEFT JOIN chat c ON c.ROWID = cmj.chat_id" }
        let stmt = try prepare(db, "SELECT COUNT(*) \(countJoins) \(clause)", binds: binds)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw ToolError("Could not count messages: \(String(cString: sqlite3_errmsg(db)))")
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    static func query(_ db: OpaquePointer, _ filter: Filter) throws -> [ChatMessage] {
        let (clause, binds) = whereClause(filter)
        let sql = """
        SELECT m.ROWID, m.guid, m.text, m.attributedBody, m.date, m.is_from_me,
               h.id, c.display_name, c.chat_identifier, m.service,
               m.associated_message_type, m.associated_message_guid,
               m.associated_message_emoji, m.cache_has_attachments, c.ROWID
        \(joins)
        \(clause)
        ORDER BY m.date DESC
        LIMIT \(max(1, min(filter.limit, 500)))
        """
        let stmt = try prepare(db, sql, binds: binds)
        defer { sqlite3_finalize(stmt) }

        // A group chat surfaces only as an opaque identifier like
        // "chat000000000000000000", which tells a caller nothing about who is in
        // it. Resolve the roster once up front rather than per row.
        let participantsByChat = chatParticipants(db)

        var out: [ChatMessage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let rowId = Int(sqlite3_column_int64(stmt, 0))
            let guid = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let body = bodyText(stmt, textColumn: 2, blobColumn: 3)

            let raw = sqlite3_column_int64(stmt, 4)
            let fromMe = sqlite3_column_int(stmt, 5) == 1
            let hid = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
            let display = sqlite3_column_text(stmt, 7).map { String(cString: $0) }
            let chatId = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
            let service = sqlite3_column_text(stmt, 9).map { String(cString: $0) }

            let amType = Int(sqlite3_column_int(stmt, 10))
            let amGuid = sqlite3_column_text(stmt, 11).map { String(cString: $0) }
            let amEmoji = sqlite3_column_text(stmt, 12).map { String(cString: $0) }

            let hasAttach = sqlite3_column_int(stmt, 13) == 1
            let chatRow = Int(sqlite3_column_int64(stmt, 14))

            let name = (display?.isEmpty == false) ? display : chatId
            out.append(ChatMessage(rowId: rowId, guid: guid, text: body,
                                   date: date(fromRaw: raw), isFromMe: fromMe,
                                   handle: hid, chatName: name, service: service,
                                   participants: participantsByChat[chatRow] ?? [],
                                   hasAttachments: hasAttach,
                                   reaction: Tapback.describe(type: amType, emoji: amEmoji),
                                   reactionTo: Tapback.targetGUID(amGuid)))
        }
        return out
    }

    /// `text` is NULL on a meaningful minority of modern rows (a few percent
    /// in practice) where the body lives only in the archived attributedBody.
    /// Treating NULL as "empty message" would silently drop them.
    private static func bodyText(_ stmt: OpaquePointer, textColumn: Int32, blobColumn: Int32) -> String {
        let body = sqlite3_column_text(stmt, textColumn).map { String(cString: $0) } ?? ""
        guard body.isEmpty, let blob = sqlite3_column_blob(stmt, blobColumn) else { return body }
        let n = Int(sqlite3_column_bytes(stmt, blobColumn))
        return decodeAttributedBody(Data(bytes: blob, count: n)) ?? ""
    }

    /// The files attached to one message.
    static func attachments(_ db: OpaquePointer, messageId: Int) -> [Attachment] {
        let sql = """
        SELECT a.filename, a.transfer_name, a.mime_type, a.total_bytes
        FROM message_attachment_join maj
        JOIN attachment a ON a.ROWID = maj.attachment_id
        WHERE maj.message_id = \(messageId)
        ORDER BY a.ROWID
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [Attachment] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Attachment(path: sqlite3_column_text(stmt, 0).map { String(cString: $0) },
                                  name: sqlite3_column_text(stmt, 1).map { String(cString: $0) },
                                  mimeType: sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                                  bytes: Int(sqlite3_column_int64(stmt, 3))))
        }
        return out
    }

    /// Conversations, most recently active first, with their last message.
    static func chats(limit: Int, since: Date?) throws -> [Chat] {
        try withDatabase { try chats($0, limit: limit, since: since) }
    }

    static func chats(_ db: OpaquePointer, limit: Int, since: Date?) throws -> [Chat] {
        var conditions = ["last_date IS NOT NULL"]
        if let since { conditions.append("last_date >= \(rawDate(since))") }
        let sql = """
        SELECT c.ROWID, c.chat_identifier, c.display_name, c.service_name,
               summary.last_date, summary.unread, summary.total
        FROM chat c
        JOIN (
            SELECT j.chat_id, MAX(m.date) AS last_date,
                   SUM(CASE WHEN m.is_from_me = 0 AND m.is_read = 0 THEN 1 ELSE 0 END) AS unread,
                   COUNT(*) AS total
            -- CROSS JOIN keeps the large message table scan sequential.
            FROM message m CROSS JOIN chat_message_join j
            WHERE j.message_id = m.ROWID AND m.item_type = 0
            GROUP BY j.chat_id
        ) summary ON summary.chat_id = c.ROWID
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY last_date DESC
        LIMIT \(max(1, min(limit, 500)))
        """
        let stmt = try prepare(db, sql, binds: [])
        defer { sqlite3_finalize(stmt) }
        let participantsByChat = chatParticipants(db)
        var out: [Chat] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let rowId = Int(sqlite3_column_int64(stmt, 0))
            let identifier = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let display = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            let service = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let lastRaw = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 4)
            let unread = Int(sqlite3_column_int64(stmt, 5))
            let total = Int(sqlite3_column_int64(stmt, 6))
            let last = lastMessage(db, chatRow: rowId)
            out.append(Chat(rowId: rowId, identifier: identifier,
                            displayName: (display?.isEmpty == false) ? display : nil,
                            service: service, participants: participantsByChat[rowId] ?? [],
                            lastDate: lastRaw.map(date(fromRaw:)),
                            lastText: last?.text ?? "", lastFromMe: last?.fromMe ?? false,
                            lastHandle: last?.handle, lastHasAttachments: last?.attachments ?? false,
                            unread: unread, messageCount: total))
        }
        return out
    }

    private static func lastMessage(_ db: OpaquePointer, chatRow: Int)
        -> (text: String, fromMe: Bool, handle: String?, attachments: Bool)? {
        let sql = """
        SELECT m.text, m.attributedBody, m.is_from_me, h.id, m.cache_has_attachments
        FROM chat_message_join j
        JOIN message m ON m.ROWID = j.message_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE j.chat_id = \(chatRow) AND m.item_type = 0
        ORDER BY m.date DESC LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (bodyText(stmt, textColumn: 0, blobColumn: 1),
                sqlite3_column_int(stmt, 2) == 1,
                sqlite3_column_text(stmt, 3).map { String(cString: $0) },
                sqlite3_column_int(stmt, 4) == 1)
    }

    private static let participantsLock = NSLock()
    private static var participantsCache: (stamp: Date, map: [Int: [String]])?

    /// chat ROWID -> the handles taking part in it. The whole join table is
    /// small but read on every query; it only changes when a chat is created
    /// or a member joins, both of which also touch the database file, so the
    /// map is reused until chat.db's modification time moves.
    static func chatParticipants(_ db: OpaquePointer) -> [Int: [String]] {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: dbURL.path)[.modificationDate] as? Date) ?? Date()
        participantsLock.lock()
        if let cached = participantsCache, cached.stamp == stamp {
            participantsLock.unlock()
            return cached.map
        }
        participantsLock.unlock()

        let sql = """
        SELECT chj.chat_id, h.id
        FROM chat_handle_join chj
        JOIN handle h ON h.ROWID = chj.handle_id
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }

        var out: [Int: [String]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let chatId = Int(sqlite3_column_int64(stmt, 0))
            guard let h = sqlite3_column_text(stmt, 1) else { continue }
            out[chatId, default: []].append(String(cString: h))
        }
        participantsLock.lock()
        participantsCache = (stamp, out)
        participantsLock.unlock()
        return out
    }

    /// Pull the plain text out of an archived `NSAttributedString`.
    ///
    /// These blobs are NeXT *typedstream* archives, not keyed archives, so
    /// `NSKeyedUnarchiver` cannot read them and the classic `NSUnarchiver` is not
    /// exposed to Swift. Rather than link a decoder for a format we only need one
    /// field from, locate the `NSString` marker and read the length-prefixed UTF-8
    /// that follows. Returns nil when the shape is not recognised, so the caller
    /// can fall back rather than emit garbage.
    static func decodeAttributedBody(_ data: Data) -> String? {
        guard let marker = data.firstRange(of: Data("NSString".utf8)) else { return nil }
        let bytes = [UInt8](data)
        let markerStart = marker.lowerBound - data.startIndex

        // Typedstream writes: ... "NSString" ... 0x2B ('+') <length> <utf8 bytes>
        var i = markerStart + "NSString".count
        let scanLimit = min(bytes.count, i + 64)
        while i < scanLimit && bytes[i] != 0x2B { i += 1 }
        guard i < scanLimit, bytes[i] == 0x2B else { return nil }
        i += 1
        guard i < bytes.count else { return nil }

        var length = Int(bytes[i]); i += 1
        if length == 0x81 {                       // 0x81 => next 2 bytes are a LE length
            guard i + 1 < bytes.count else { return nil }
            length = Int(bytes[i]) | (Int(bytes[i + 1]) << 8)
            i += 2
        }
        guard length > 0, i + length <= bytes.count else { return nil }
        return String(bytes: bytes[i..<(i + length)], encoding: .utf8)
    }

    /// Confirm what actually happened to the message we just dispatched.
    ///
    /// A successful Apple Event means only "Messages accepted the request" — it
    /// says nothing about delivery. Sending to a number not registered with
    /// iMessage returns no AppleScript error at all, yet lands in chat.db with
    /// `is_sent = 0` and a non-zero `error`. Reporting the Apple Event's success
    /// as "sent" would therefore be a lie, so poll briefly for the real outcome.
    ///
    /// Returns nil if no row appeared in time — genuinely unknown, and the caller
    /// says so rather than guessing.
    static func confirmDelivery(to recipient: String, within seconds: Double) -> (isSent: Bool, error: Int)? {
        // One connection for the whole wait: each SELECT starts a fresh read
        // transaction, so it sees rows Messages.app committed since the last one.
        (try? withDatabase { db -> (isSent: Bool, error: Int)? in
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                Thread.sleep(forTimeInterval: 0.4)
                guard let row = latestOutgoing(db, to: recipient) else { continue }
                // error stays 0 while in flight; wait for a verdict either way.
                if row.isSent || row.error != 0 { return row }
            }
            return latestOutgoing(db, to: recipient)
        }) ?? nil
    }

    /// Minimal single-row read used only by delivery confirmation.
    static func latestOutgoing(_ db: OpaquePointer, to handleExact: String) -> (isSent: Bool, error: Int)? {
        let sql = """
        SELECT m.is_sent, m.error FROM chat_message_join j
        JOIN message m ON m.ROWID = j.message_id
        WHERE j.chat_id IN (SELECT ROWID FROM chat WHERE chat_identifier = ?1)
          AND m.is_from_me = 1
        ORDER BY m.date DESC LIMIT 1
        """
        // Chat first, then its messages through the join table's
        // (chat_id, message_id) key. Joining from `message` instead made SQLite
        // scan the whole join table on every poll (~70 ms at 400k messages).
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, handleExact, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (sqlite3_column_int(stmt, 0) == 1, Int(sqlite3_column_int(stmt, 1)))
    }

    // MARK: - Sending

    /// Send via Apple Events to Messages.app. In-process `NSAppleScript` for the
    /// same reason as Notes: the automation grant then attaches to this binary
    /// rather than to `osascript`.
    ///
    /// Automation grants are per target app, so the existing Notes grant does not
    /// cover Messages -- the first call raises its own prompt.
    static func send(to recipient: String, body: String) throws {
        // `with timeout` is not cosmetic. NSAppleScript blocks the calling
        // thread until the Apple Event returns, and every tool call runs on the
        // HTTP transport's single serial dispatch queue -- so one Apple Event
        // that never comes back (Messages not yet authorized, an unresolvable
        // recipient, the app mid-launch) wedges the ENTIRE daemon, not just this
        // request. AppleScript's default timeout is two minutes; 20s bounds the
        // damage and surfaces a real error instead of a hang.
        let source = """
        with timeout of 20 seconds
            tell application "Messages"
                set targetService to 1st account whose service type = iMessage
                set targetBuddy to participant \(NotesStore.quote(recipient)) of targetService
                send \(NotesStore.quote(body)) to targetBuddy
            end tell
        end timeout
        """
        guard let script = NSAppleScript(source: source) else {
            throw ToolError("Could not compile the Messages script.")
        }
        var error: NSDictionary?
        _ = script.executeAndReturnError(&error)
        guard let error else { return }

        let code = (error[NSAppleScript.errorNumber] as? Int) ?? 0
        let message = (error[NSAppleScript.errorMessage] as? String) ?? "unknown AppleScript error"
        switch code {
        case -1743:
            throw ToolError(
                "Not authorized to control Messages. Approve it in System Settings > Privacy & " +
                "Security > Automation under Homeport, then retry. The prompt only appears " +
                "from a GUI host, so trigger this once from Claude Desktop if a background run fails.")
        case -600, -609:
            throw ToolError("Messages is not running and could not be launched.")
        case -1712:
            throw ToolError(
                "Timed out talking to Messages after 20s. If this is the first send, the Automation " +
                "prompt cannot appear from the background daemon -- run " +
                "`open -a Homeport.app --args --grant` once, or trigger messages_send from " +
                "Claude Desktop, and approve the Messages prompt.")
        case -1728:
            throw ToolError(
                "Messages could not resolve '\(recipient)'. Use a full phone number in E.164 form " +
                "(+15551234567) or an Apple ID email that already has a conversation.")
        default:
            throw ToolError("Messages scripting failed (\(code)): \(message)")
        }
    }
}
