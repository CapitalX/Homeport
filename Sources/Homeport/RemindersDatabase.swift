import Foundation
import SQLite3

/// Read-only view of the Reminders database for what EventKit cannot see:
/// list groups, sections, tags and subtasks. Writes never come here; they go
/// through ReminderKit (`CReminderKit`), so they sync. Needs Full Disk Access,
/// which the bridge already holds for Messages.
///
/// Column names are Core Data's and differ between macOS releases, so every
/// optional column is checked against the live schema before it is used.
enum RemindersDatabase {
    struct Section { let id: String; let name: String; let listId: String }
    struct Group { let id: String; let name: String }
    struct ReminderInfo {
        var tags: [String] = []
        var sectionId: String?
        var parentId: String?
        var subtaskCount = 0
    }

    struct Snapshot {
        var groups: [Group] = []
        /// list id -> group id, for lists inside a group
        var listGroup: [String: String] = [:]
        var sections: [Section] = []
        /// keyed by uppercased reminder id
        var reminders: [String: ReminderInfo] = [:]

        func info(_ reminderId: String) -> ReminderInfo? { reminders[reminderId.uppercased()] }
        func sections(inList listId: String) -> [Section] {
            sections.filter { $0.listId.caseInsensitiveCompare(listId) == .orderedSame }
        }
        func group(forList listId: String) -> Group? {
            listGroup[listId.uppercased()].flatMap { id in groups.first { $0.id == id } }
        }
        /// A group by id or (case-insensitive) name; nil when absent, error when ambiguous.
        func resolveGroup(_ value: String) throws -> Group? {
            if let byId = groups.first(where: { $0.id.caseInsensitiveCompare(value) == .orderedSame }) { return byId }
            let named = groups.filter { $0.name.caseInsensitiveCompare(value) == .orderedSame }
            if named.count > 1 { throw ToolError("Several groups are named `\(value)`; pass the group id.") }
            return named.first
        }
        func resolveSection(_ value: String, inList listId: String) throws -> Section? {
            let candidates = sections(inList: listId)
            if let byId = candidates.first(where: { $0.id.caseInsensitiveCompare(value) == .orderedSame }) { return byId }
            let named = candidates.filter { $0.name.caseInsensitiveCompare(value) == .orderedSame }
            if named.count > 1 { throw ToolError("Several sections in this list are named `\(value)`; pass the section id.") }
            return named.first
        }

        mutating func merge(_ other: Snapshot) {
            groups += other.groups
            listGroup.merge(other.listGroup) { a, _ in a }
            sections += other.sections
            reminders.merge(other.reminders) { a, _ in a }
        }
    }

    static var storesDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.reminders/Container_v1/Stores")
    }

    /// Every account store merged. Throws a plain reason when the database
    /// cannot be read, so callers can report it instead of guessing.
    static func load() throws -> Snapshot {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: storesDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "sqlite" }
        } catch {
            throw ToolError("The Reminders database is not readable (grant Full Disk Access to Homeport.app).")
        }
        var merged = Snapshot()
        for file in files {
            // A store without the reminders table (an empty local account) is skipped, not an error.
            if let snapshot = try? read(file) { merged.merge(snapshot) }
        }
        return merged
    }

    /// One store, opened read-only in place.
    static func read(_ url: URL) throws -> Snapshot {
        var handle: OpaquePointer?
        let uri = "file:" + (url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path) + "?mode=ro"
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db = handle else {
            sqlite3_close(handle)
            throw ToolError("Could not open \(url.lastPathComponent).")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)

        func columns(_ table: String) -> Set<String> {
            var out: Set<String> = []
            try? rows(db, "PRAGMA table_info(\(table))") { out.insert(text($0, 1) ?? "") }
            return out
        }
        let listCols = columns("ZREMCDBASELIST"), reminderCols = columns("ZREMCDREMINDER")
        guard reminderCols.contains("ZCKIDENTIFIER"), listCols.contains("ZCKIDENTIFIER") else {
            throw ToolError("\(url.lastPathComponent) has no reminders.")
        }
        func pick(_ cols: Set<String>, _ names: [String], _ fallback: String = "NULL") -> String {
            let present = names.filter(cols.contains)
            return present.isEmpty ? fallback : present.count == 1 ? present[0] : "COALESCE(\(present.joined(separator: ", ")))"
        }

        var snapshot = Snapshot()
        var listIdByPk: [Int64: String] = [:]
        var parentPkByList: [String: Int64] = [:]
        var memberships: [String: [String: String]] = [:]   // list id -> member -> section
        let smartFilter = listCols.contains("ZSMARTLISTTYPE") ? "AND ZSMARTLISTTYPE IS NULL" : ""
        try rows(db, """
            SELECT Z_PK, ZCKIDENTIFIER, ZNAME, \(pick(listCols, ["ZISGROUP"], "0")),
                   \(pick(listCols, ["ZPARENTLIST", "ZPARENTLIST1"])),
                   \(pick(listCols, ["ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA"]))
            FROM ZREMCDBASELIST
            WHERE COALESCE(ZMARKEDFORDELETION, 0) = 0 AND ZCKIDENTIFIER IS NOT NULL \(smartFilter)
            """) { row in
            guard let id = text(row, 1)?.uppercased() else { return }
            listIdByPk[sqlite3_column_int64(row, 0)] = id
            if sqlite3_column_int64(row, 3) != 0 {
                snapshot.groups.append(Group(id: id, name: text(row, 2) ?? ""))
            }
            if sqlite3_column_type(row, 4) != SQLITE_NULL { parentPkByList[id] = sqlite3_column_int64(row, 4) }
            if let data = blob(row, 5) { memberships[id] = effectiveMemberships(data) }
        }
        let groupIds = Set(snapshot.groups.map(\.id))
        for (list, parentPk) in parentPkByList {
            if let group = listIdByPk[parentPk], groupIds.contains(group) { snapshot.listGroup[list] = group }
        }

        let sectionCols = columns("ZREMCDBASESECTION")
        if sectionCols.contains("ZLIST") {
            try rows(db, """
                SELECT ZCKIDENTIFIER, ZDISPLAYNAME, ZLIST FROM ZREMCDBASESECTION
                WHERE COALESCE(ZMARKEDFORDELETION, 0) = 0 AND ZLIST IS NOT NULL AND ZCKIDENTIFIER IS NOT NULL
                ORDER BY Z_PK
                """) { row in
                guard let id = text(row, 0)?.uppercased(), let list = listIdByPk[sqlite3_column_int64(row, 2)] else { return }
                snapshot.sections.append(Section(id: id, name: text(row, 1) ?? "", listId: list))
            }
        }
        let liveSections = Set(snapshot.sections.map { "\($0.listId)/\($0.id)" })

        var idByPk: [Int64: String] = [:]
        var parentByChild: [String: Int64] = [:]
        try rows(db, """
            SELECT Z_PK, ZCKIDENTIFIER, \(pick(reminderCols, ["ZPARENTREMINDER"])), \(pick(reminderCols, ["ZLIST"]))
            FROM ZREMCDREMINDER WHERE COALESCE(ZMARKEDFORDELETION, 0) = 0 AND ZCKIDENTIFIER IS NOT NULL
            """) { row in
            guard let id = text(row, 1)?.uppercased() else { return }
            idByPk[sqlite3_column_int64(row, 0)] = id
            var info = ReminderInfo()
            if let list = listIdByPk[sqlite3_column_int64(row, 3)],
               let section = memberships[list]?[id], liveSections.contains("\(list)/\(section)") {
                info.sectionId = section
            }
            if sqlite3_column_type(row, 2) != SQLITE_NULL { parentByChild[id] = sqlite3_column_int64(row, 2) }
            snapshot.reminders[id] = info
        }
        for (child, parentPk) in parentByChild {
            guard let parent = idByPk[parentPk] else { continue }
            snapshot.reminders[child]?.parentId = parent
            snapshot.reminders[parent]?.subtaskCount += 1
        }

        // A tag is a ZREMCDOBJECT row pointing at a label; which numbered
        // ZREMINDER column holds its reminder varies by release, so take whichever is set.
        let objectCols = columns("ZREMCDOBJECT")
        let reminderFK = objectCols.filter { $0.range(of: "^ZREMINDER[0-9]*$", options: .regularExpression) != nil }.sorted()
        if objectCols.contains("ZHASHTAGLABEL"), !reminderFK.isEmpty, !columns("ZREMCDHASHTAGLABEL").isEmpty {
            try rows(db, """
                SELECT \(pick(objectCols, reminderFK)), h.ZNAME FROM ZREMCDOBJECT o
                JOIN ZREMCDHASHTAGLABEL h ON o.ZHASHTAGLABEL = h.Z_PK
                WHERE COALESCE(o.ZMARKEDFORDELETION, 0) = 0
                """) { row in
                guard let id = idByPk[sqlite3_column_int64(row, 0)], let tag = text(row, 1), !tag.isEmpty else { return }
                if snapshot.reminders[id]?.tags.contains(tag) == false { snapshot.reminders[id]?.tags.append(tag) }
            }
        }
        return snapshot
    }

    /// The section each reminder is in, from a list's membership JSON.
    /// ReminderKit keeps every membership ever written; per member the newest
    /// `modifiedOn` wins, and a newest obsolete entry means "in no section".
    static func effectiveMemberships(_ data: Data) -> [String: String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
              let all = root["memberships"] as? [JSONObject] else { return [:] }
        var newest: [String: (date: Double, group: String?)] = [:]
        for entry in all {
            guard let member = (entry["memberID"] as? String)?.uppercased(), !member.isEmpty else { continue }
            let date = (entry["modifiedOn"] as? NSNumber)?.doubleValue ?? 0
            let group = (entry["isObsolete"] as? Bool == true) ? nil : (entry["groupID"] as? String)?.uppercased()
            if let seen = newest[member], seen.date > date { continue }
            newest[member] = (date, group)
        }
        return newest.compactMapValues(\.group)
    }

    // MARK: SQLite plumbing (schema identifiers only; no caller text reaches SQL)

    private static func rows(_ db: OpaquePointer, _ sql: String, _ consume: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw ToolError("Reminders database query failed: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW { try consume(statement) }
    }

    private static func text(_ row: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(row, index).map { String(cString: $0) }
    }

    private static func blob(_ row: OpaquePointer, _ index: Int32) -> Data? {
        guard sqlite3_column_type(row, index) != SQLITE_NULL, let bytes = sqlite3_column_blob(row, index) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, index)))
    }
}
