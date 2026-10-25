import Foundation
import SQLite3

/// Only the private copy is opened by SQLite. A snapshot is immutable, so the
/// background privacy refresh and foreground requests can safely share it.
final class NotesDatabase {
    struct Account {
        let id: String
        let name: String
    }

    struct Folder {
        let id: String
        let name: String
        let path: String
        let account: Account

        func matches(_ value: String) -> Bool { value == id || value == name || value == path }
        var metadata: JSONObject {
            ["id": id, "folder": name, "folderPath": path, "account": account.name]
        }
    }

    struct Note {
        let id: String
        let title: String
        let folder: Folder
        let modified: String
        let snippet: String
        let text: String?

        func metadata(text: String) -> JSONObject {
            ["id": id, "title": title, "folder": folder.name, "folderPath": folder.path,
             "account": folder.account.name, "modified": modified, "characters": text.count,
             "snippet": String(text.prefix(160)).replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)]
        }

        func body(text: String) -> JSONObject {
            ["id": id, "title": title, "folder": folder.name, "folderPath": folder.path,
             "modified": modified, "format": "plaintext", "body": text]
        }
    }

    struct Snapshot {
        let accounts: [Account]
        let folders: [Folder]
        let notes: [Note]

        func resolveFolder(_ value: String, account: String?) throws -> Folder {
            let matches = folders.filter { $0.matches(value) && (account == nil || $0.account.name == account) }
            guard matches.count == 1, let folder = matches.first else {
                throw ToolError(matches.isEmpty ? "No folder named \(value)." :
                    "Folder \(value) is ambiguous. Use its id or folderPath and account from notes_folders.")
            }
            return folder
        }

        func resolveAccount(_ name: String?) throws -> Account {
            let matches = accounts.filter { name == nil || $0.name == name }
            guard matches.count == 1, let account = matches.first else {
                throw ToolError("Specify one existing account for the new folder.")
            }
            return account
        }

        var folderMetadata: [JSONObject] {
            let counts = Dictionary(grouping: notes, by: { $0.folder.id }).mapValues(\.count)
            return folders.map { folder in
                var row = folder.metadata
                row["noteCount"] = counts[folder.id] ?? 0
                return row
            }
        }
    }

    static let shared = NotesDatabase(source: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite"))

    private let source: URL
    private let lock = NSLock()
    private var cached: Snapshot?
    private var stamp: [FileStamp]?
    private var warned = false
    private var pendingWriteStamp: [FileStamp]?
    private var pendingWriteUntil = Date.distantPast
    private struct PendingWrite: Error {}

    init(source: URL) { self.source = source }

    private struct FileStamp: Equatable {
        let size: UInt64
        let modified: Date
        let inode: UInt64
    }

    private func fingerprint() throws -> [FileStamp] {
        try ["", "-wal", "-shm"].map { suffix in
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: source.path + suffix)
                guard attrs[.type] as? FileAttributeType == .typeRegular else {
                    throw ToolError("Notes database files must be regular files, not links.")
                }
                guard let size = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date,
                      let inode = attrs[.systemFileNumber] as? NSNumber else {
                    throw ToolError("Cannot inspect the Notes database.")
                }
                return FileStamp(size: size.uint64Value, modified: date, inode: inode.uint64Value)
            } catch let error as CocoaError where !suffix.isEmpty && error.code == .fileReadNoSuchFile {
                return FileStamp(size: 0, modified: .distantPast, inode: 0)
            }
        }
    }

    func invalidate(afterWrite: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        if afterWrite {
            pendingWriteStamp = stamp ?? pendingWriteStamp
            // shortcut: allow five seconds for a delayed flush; extend if live
            // measurements show Notes acknowledging writes further ahead of disk.
            pendingWriteUntil = Date().addingTimeInterval(5)
        }
        cached = nil
        stamp = nil
    }

    func available() -> Snapshot? {
        do { return try snapshot() } catch is PendingWrite {
            // Notes may acknowledge a mutation before flushing Core Data.
            // Until its files change, app reads preserve read-after-write.
            return nil
        } catch {
            lock.lock(); defer { lock.unlock() }
            if !warned {
                // No schema values, paths or note content in diagnostics.
                Log.warn("notes: database unavailable or unsupported; using AppleScript. Check Full Disk Access.")
                warned = true
            }
            return nil
        }
    }

    func snapshot() throws -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let current = try fingerprint()
        if current == pendingWriteStamp, Date() < pendingWriteUntil { throw PendingWrite() }
        pendingWriteStamp = nil
        if current == stamp, let cached { return cached }
        cached = nil; stamp = nil
        // A checkpoint or sync during the copy can mix generations. Never use
        // that copy or return the previous (potentially private) snapshot.
        for _ in 0..<3 {
            let before = try fingerprint()
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("homeport-notes-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: temp) }
            let copy = temp.appendingPathComponent("NoteStore.sqlite")
            do {
                for (index, suffix) in ["", "-wal", "-shm"].enumerated() where before[index].inode != 0 {
                    let destination = URL(fileURLWithPath: copy.path + suffix)
                    try FileManager.default.copyItem(at: URL(fileURLWithPath: source.path + suffix), to: destination)
                    guard try FileManager.default.attributesOfItem(atPath: destination.path)[.type] as? FileAttributeType == .typeRegular else {
                        throw ToolError("Notes snapshot must not contain links.")
                    }
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                }
                guard before == (try fingerprint()) else { continue }
                let result = try Self.readCopy(copy)
                guard before == (try fingerprint()) else { continue }
                cached = result; stamp = before
                return result
            } catch {
                if before != (try fingerprint()) { continue }
                throw error
            }
        }
        throw ToolError("Notes changed while copying its database.")
    }

    /// Schema identifiers are fixed here; caller strings never enter SQL.
    static func readCopy(_ url: URL) throws -> Snapshot {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            throw ToolError("Cannot open the Notes snapshot.")
        }
        defer { sqlite3_close(db) }
        func rows(_ sql: String, _ consume: (OpaquePointer) throws -> Void) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw ToolError("Unsupported Notes database schema.")
            }
            defer { sqlite3_finalize(statement) }
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW { try consume(statement); status = sqlite3_step(statement) }
            guard status == SQLITE_DONE else { throw ToolError("Could not read the Notes snapshot.") }
        }
        func string(_ row: OpaquePointer, _ index: Int32) -> String? {
            guard let bytes = sqlite3_column_text(row, index) else { return nil }
            return String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, index))), encoding: .utf8)
        }
        func integer(_ row: OpaquePointer, _ index: Int32) -> Int64 { sqlite3_column_int64(row, index) }
        var columns = Set<String>()
        try rows("PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)") { if let name = string($0, 1) { columns.insert(name) } }
        let required: Set<String> = ["Z_PK", "Z_ENT", "ZNAME", "ZTITLE1", "ZTITLE2", "ZOWNER", "ZPARENT",
            "ZFOLDER", "ZFOLDERTYPE", "ZMARKEDFORDELETION", "ZISHIDDENNOTECONTAINER", "ZIDENTIFIER",
            "ZISPASSWORDPROTECTED", "ZMODIFICATIONDATE1"]
        guard required.isSubset(of: columns) else { throw ToolError("Unsupported Notes database schema.") }
        var entities: [String: Int64] = [:]
        try rows("SELECT Z_NAME, Z_ENT FROM Z_PRIMARYKEY") { row in
            if let name = string(row, 0) { entities[name] = integer(row, 1) }
        }
        guard let accountEntity = entities["ICAccount"], let folderEntity = entities["ICFolder"],
              let noteEntity = entities["ICNote"] else { throw ToolError("Unsupported Notes entities.") }
        var storeUUID: String?
        try rows("SELECT Z_UUID FROM Z_METADATA") { storeUUID = string($0, 0) }
        guard let uuid = storeUUID, UUID(uuidString: uuid) != nil else { throw ToolError("Invalid Notes store identity.") }
        func id(_ entity: String, _ pk: Int64) -> String { "x-coredata://\(uuid)/\(entity)/p\(pk)" }
        var accounts: [Int64: Account] = [:]
        try rows("SELECT Z_PK, ZNAME FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = \(accountEntity) AND COALESCE(ZMARKEDFORDELETION, 0) = 0") { row in
            if let name = string(row, 1) { accounts[integer(row, 0)] = Account(id: id("ICAccount", integer(row, 0)), name: name) }
        }
        struct RawFolder {
            let pk: Int64; let name: String; let owner: Int64; let parent: Int64
        }
        var rawFolders: [Int64: RawFolder] = [:]
        try rows("""
            SELECT Z_PK, ZTITLE2, ZOWNER, ZPARENT FROM ZICCLOUDSYNCINGOBJECT
            WHERE Z_ENT = \(folderEntity) AND COALESCE(ZMARKEDFORDELETION, 0) = 0
                AND COALESCE(ZFOLDERTYPE, 0) != 1 AND COALESCE(ZISHIDDENNOTECONTAINER, 0) = 0
                AND COALESCE(ZIDENTIFIER, '') NOT LIKE 'TrashFolder-%'
            """) { row in
            if let name = string(row, 1) {
                let pk = integer(row, 0)
                rawFolders[pk] = RawFolder(pk: pk, name: name, owner: integer(row, 2), parent: integer(row, 3))
            }
        }
        var folders: [Int64: Folder] = [:]
        func resolve(_ pk: Int64, visited: Set<Int64>) -> Folder? {
            if let folder = folders[pk] { return folder }
            guard !visited.contains(pk), visited.count < 100, let row = rawFolders[pk] else { return nil }
            let parent = row.parent == 0 ? nil : resolve(row.parent, visited: visited.union([pk]))
            guard row.parent == 0 || parent != nil,
                  let account = accounts[row.owner] ?? parent?.account else { return nil }
            guard parent == nil || parent?.account.id == account.id else { return nil }
            let segment = row.name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "/", with: "\\/")
            let path = parent.map { $0.path + "/" + segment } ?? segment
            let folder = Folder(id: id("ICFolder", pk), name: row.name, path: path, account: account)
            folders[pk] = folder
            return folder
        }
        for pk in rawFolders.keys { _ = resolve(pk, visited: []) }
        var notes: [Note] = []
        let snippet = columns.contains("ZSNIPPET") ? "n.ZSNIPPET" : "NULL"
        let formatter = ISO8601DateFormatter()
        try rows("""
            SELECT n.Z_PK, n.ZTITLE1, n.ZFOLDER, n.ZMODIFICATIONDATE1, \(snippet), n.ZISPASSWORDPROTECTED,
                (SELECT d.ZDATA FROM ZICNOTEDATA d WHERE d.ZNOTE = n.Z_PK ORDER BY d.Z_PK DESC LIMIT 1)
            FROM ZICCLOUDSYNCINGOBJECT n
            WHERE n.Z_ENT = \(noteEntity) AND COALESCE(n.ZMARKEDFORDELETION, 0) = 0
            ORDER BY n.ZMODIFICATIONDATE1 DESC, n.Z_PK
            """) { row in
            // Share/invitation-only rows have no visible, account-owned folder.
            guard let folder = folders[integer(row, 2)], let title = string(row, 1) else { return }
            let locked = integer(row, 5) != 0
            var text: String?
            if !locked, let bytes = sqlite3_column_blob(row, 6) {
                text = NotesBody.decode(Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 6))))
            }
            let date = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 3))
            notes.append(Note(id: id("ICNote", integer(row, 0)), title: title, folder: folder,
                              modified: formatter.string(from: date), snippet: locked ? "" : (string(row, 4) ?? ""), text: text))
        }
        return Snapshot(accounts: accounts.values.sorted { $0.id < $1.id },
                        folders: folders.values.sorted { ($0.account.name, $0.path, $0.id) < ($1.account.name, $1.path, $1.id) },
                        notes: notes)
    }
}
