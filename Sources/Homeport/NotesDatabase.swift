import Foundation
import SQLite3
import Darwin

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
        var parentId: String? = nil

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
        var identifier: String? = nil
        /// Set when `text` is nil only because of embedded objects; search-only.
        var searchText: String? = nil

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
        var bodyFailures: [String] = []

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

    static let shared = NotesDatabase(container: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.apple.notes", isDirectory: true))

    private let source: URL
    private let container: URL?
    private let log: (String) -> Void
    private let lock = NSLock()
    private var stores: [URL: NotesDatabase] = [:]
    private var cached: Snapshot?
    private var stamp: [FileStamp]?
    private var warned = false
    private var warnedBody = false
    private var pendingWriteStamp: [FileStamp]?
    private var pendingWriteUntil = Date.distantPast
    private struct PendingWrite: Error {}
    private struct Diagnostic: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    init(source: URL, log: @escaping (String) -> Void = Log.warn) {
        self.source = source
        self.container = nil
        self.log = log
    }

    init(container: URL, log: @escaping (String) -> Void = Log.warn) {
        self.source = container.appendingPathComponent("NoteStore.sqlite")
        self.container = container
        self.log = log
    }

    private static func pathStatus(_ url: URL) -> String {
        let fm = FileManager.default
        return "exists=\(fm.fileExists(atPath: url.path)) readable=\(fm.isReadableFile(atPath: url.path))"
    }

    /// Discover both the shared store and macOS account-scoped stores. Never
    /// return a partial account set when one discovered store cannot be read.
    static func sources(in container: URL) throws -> [URL] {
        let fm = FileManager.default
        let root = container.appendingPathComponent("NoteStore.sqlite")
        func exists(_ url: URL) throws -> Bool {
            do {
                _ = try fm.attributesOfItem(atPath: url.path)
                return true
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return false
            } catch {
                throw Diagnostic("\(pathStatus(url)); \(fileError(error))")
            }
        }
        var result = try exists(root) ? [root] : []
        let accounts = container.appendingPathComponent("Accounts", isDirectory: true)
        if try exists(accounts) {
            do {
                for directory in try fm.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
                    guard UUID(uuidString: directory.lastPathComponent) != nil else { continue }
                    let attrs = try fm.attributesOfItem(atPath: directory.path)
                    guard attrs[.type] as? FileAttributeType == .typeDirectory else { continue }
                    let candidate = directory.appendingPathComponent("NoteStore.sqlite")
                    if try exists(candidate) { result.append(candidate) }
                }
            } catch {
                let detail = (error as? Diagnostic)?.description ?? fileError(error)
                throw Diagnostic("\(pathStatus(root)); Accounts discovery failed: \(pathStatus(accounts)); \(detail)")
            }
        }
        guard !result.isEmpty else {
            throw Diagnostic("no NoteStore.sqlite found; \(pathStatus(root)); \(pathStatus(accounts))")
        }
        return result
    }

    private static func fileError(_ error: Error) -> String {
        // NSError descriptions/userInfo can include arbitrary data. Keep only codes.
        let error = error as NSError
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        return "filesystem code=\(error.code)"
            + (underlying.map { " underlying-code=\($0.code)" } ?? "")
    }

    /// Serialize copy creation/use and startup cleanup across bridge processes.
    /// A process crash releases flock, so its private copy is swept on restart.
    private static func withCopyLock<T>(directory: URL, wait: Bool = true, _ work: () throws -> T) throws -> T? {
        let path = directory.appendingPathComponent("homeport-notes.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Diagnostic("snapshot lock open failed: errno=\(errno)") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | (wait ? 0 : LOCK_NB)) == 0 else {
            if !wait && errno == EWOULDBLOCK { return nil }
            throw Diagnostic("snapshot lock failed: errno=\(errno)")
        }
        defer { flock(fd, LOCK_UN) }
        return try work()
    }

    static func sweepStaleCopies(directory: URL = FileManager.default.temporaryDirectory, wait: Bool = true) {
        do {
            _ = try withCopyLock(directory: directory, wait: wait) {
                let fm = FileManager.default
                for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    let prefix = "homeport-notes-"
                    guard url.lastPathComponent.hasPrefix(prefix),
                          UUID(uuidString: String(url.lastPathComponent.dropFirst(prefix.count))) != nil else { continue }
                    let attrs = try fm.attributesOfItem(atPath: url.path)
                    guard attrs[.type] as? FileAttributeType == .typeDirectory,
                          (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { continue }
                    try fm.removeItem(at: url)
                }
            }
        } catch { Log.warn("notes: stale snapshot cleanup failed; \(fileError(error))") }
    }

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
                    throw Diagnostic("file must be regular, not a link")
                }
                guard let size = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date,
                      let inode = attrs[.systemFileNumber] as? NSNumber else {
                    throw Diagnostic("missing size/modification/inode attributes")
                }
                return FileStamp(size: size.uint64Value, modified: date, inode: inode.uint64Value)
            } catch let error as CocoaError where !suffix.isEmpty && error.code == .fileReadNoSuchFile {
                return FileStamp(size: 0, modified: .distantPast, inode: 0)
            }
        }
    }

    func invalidate(afterWrite: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        for store in stores.values { store.invalidate(afterWrite: afterWrite) }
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
        do {
            let result = try snapshot()
            lock.lock(); defer { lock.unlock() }
            if !warnedBody, !result.bodyFailures.isEmpty {
                log("notes: body-decode fallback; " + result.bodyFailures.joined(separator: "; ") + "; using AppleScript for affected bodies")
                warnedBody = true
            }
            return result
        } catch is PendingWrite {
            // Notes may acknowledge a mutation before flushing Core Data.
            // Until its files change, app reads preserve read-after-write.
            return nil
        } catch {
            lock.lock(); defer { lock.unlock() }
            if !warned {
                log("notes: database unavailable; \((error as? Diagnostic)?.description ?? Self.fileError(error)); using AppleScript. Check Full Disk Access if unreadable.")
                warned = true
            }
            return nil
        }
    }

    func snapshot() throws -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        if let container {
            let urls = try Self.sources(in: container)
            var accounts: [String: Account] = [:], folders: [String: Folder] = [:], notes: [String: Note] = [:]
            var failures: [String] = []
            for url in urls {
                let store = stores[url] ?? NotesDatabase(source: url)
                stores[url] = store
                let snapshot = try store.snapshot()
                for account in snapshot.accounts { accounts[account.id] = account }
                for folder in snapshot.folders { folders[folder.id] = folder }
                for note in snapshot.notes { notes[note.id] = note }
                failures += snapshot.bodyFailures
            }
            stores = stores.filter { urls.contains($0.key) }
            return Snapshot(accounts: accounts.values.sorted { $0.id < $1.id },
                            folders: folders.values.sorted { ($0.account.name, $0.path, $0.id) < ($1.account.name, $1.path, $1.id) },
                            notes: notes.values.sorted { ($0.modified, $0.id) > ($1.modified, $1.id) }, bodyFailures: failures)
        }
        do { return try snapshotSource() }
        catch is PendingWrite { throw PendingWrite() }
        catch {
            let detail = (error as? Diagnostic)?.description ?? Self.fileError(error)
            throw Diagnostic("\(Self.pathStatus(source)); \(detail)")
        }
    }

    private func snapshotSource() throws -> Snapshot {
        let current = try fingerprint()
        if current == pendingWriteStamp, Date() < pendingWriteUntil { throw PendingWrite() }
        pendingWriteStamp = nil
        if current == stamp, let cached { return cached }
        cached = nil; stamp = nil
        // A checkpoint or sync during the copy can mix generations. Never use
        // that copy or return the previous (potentially private) snapshot.
        return try Self.withCopyLock(directory: FileManager.default.temporaryDirectory) {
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
                            throw Diagnostic("snapshot copy is not a regular file")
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
            throw Diagnostic("Notes changed during all three snapshot attempts")
        }!
    }

    /// Schema identifiers are fixed here; caller strings never enter SQL.
    static func readCopy(_ url: URL) throws -> Snapshot {
        var handle: OpaquePointer?
        // A checkpointed WAL-mode database can have no sidecars. Immutable
        // mode lets SQLite read that private main-file copy without attempting
        // to create a WAL. Never use immutable when copied WAL frames exist.
        let walSize = (try? FileManager.default.attributesOfItem(atPath: url.path + "-wal")[.size] as? NSNumber)?.uint64Value ?? 0
        let path = walSize == 0 ? url.absoluteString + "?immutable=1" : url.path
        let opened = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard opened == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            throw Diagnostic("sqlite3 open code=\(opened)")
        }
        defer { sqlite3_close(db) }
        func rows(_ sql: String, _ consume: (OpaquePointer) throws -> Void) throws {
            var statement: OpaquePointer?
            let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
            guard prepared == SQLITE_OK, let statement else {
                if let statement { sqlite3_finalize(statement) }
                throw Diagnostic("sqlite3 prepare code=\(prepared) extended=\(sqlite3_extended_errcode(db))")
            }
            defer { sqlite3_finalize(statement) }
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW { try consume(statement); status = sqlite3_step(statement) }
            guard status == SQLITE_DONE else {
                throw Diagnostic("sqlite3 step code=\(status) extended=\(sqlite3_extended_errcode(db))")
            }
        }
        func string(_ row: OpaquePointer, _ index: Int32) -> String? {
            guard let bytes = sqlite3_column_text(row, index) else { return nil }
            return String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, index))), encoding: .utf8)
        }
        func integer(_ row: OpaquePointer, _ index: Int32) -> Int64 { sqlite3_column_int64(row, index) }
        var schema: [String: Set<String>] = [:]
        var missing: [String] = []
        for table in ["ZICCLOUDSYNCINGOBJECT", "Z_PRIMARYKEY", "Z_METADATA", "ZICNOTEDATA"] {
            var names = Set<String>()
            try rows("PRAGMA table_info(\(table))") { if let name = string($0, 1) { names.insert(name.uppercased()) } }
            schema[table] = names
            if names.isEmpty { missing.append("table \(table)") }
        }
        let columns = schema["ZICCLOUDSYNCINGOBJECT"]!
        // Only known stems plus numeric suffixes enter SQL; no schema values or
        // caller input become SQL identifiers. Coalesce per row for mixed versions.
        func variants(_ preferred: [String]) -> [String] {
            var names = preferred.filter { columns.contains($0) }
            for base in preferred {
                let stem = String(base.replacingOccurrences(of: "[0-9]+$", with: "", options: .regularExpression))
                names += columns.filter { name in
                    let suffix = name.dropFirst(stem.count)
                    return name.hasPrefix(stem) && !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && $0.isNumber }
                }.sorted().filter { !names.contains($0) }
            }
            return names
        }
        func field(_ preferred: [String], alias: String = "", required: Bool = true,
                   safetyFlag: Bool = false, equals: Int? = nil) -> String {
            let names = variants(preferred)
            if names.isEmpty {
                if required { missing.append("ZICCLOUDSYNCINGOBJECT.(" + preferred.joined(separator: "|") + "; numeric variants accepted)") }
                return "NULL"
            }
            let refs = names.map { alias + "\"" + $0 + "\"" }
            if safetyFlag {
                // Never let an old zero mask a newer locked/deleted/hidden flag.
                let comparison = equals.map { "= \($0)" } ?? "!= 0"
                return "(" + refs.map { "COALESCE(\($0), 0) \(comparison)" }.joined(separator: " OR ") + ")"
            }
            return refs.count == 1 ? refs[0] : "COALESCE(" + refs.joined(separator: ", ") + ")"
        }
        for (table, required) in ["ZICCLOUDSYNCINGOBJECT": ["Z_PK", "Z_ENT"],
                                  "Z_PRIMARYKEY": ["Z_NAME", "Z_ENT"], "Z_METADATA": ["Z_UUID"],
                                  "ZICNOTEDATA": ["Z_PK", "ZNOTE", "ZDATA"]] {
            for name in required where !schema[table, default: []].contains(name) { missing.append("\(table).\(name)") }
        }
        let accountName = field(["ZNAME", "ZNAME1"])
        let noteTitle = field(["ZTITLE1", "ZTITLE2", "ZTITLE"], alias: "n.")
        let folderTitle = field(["ZTITLE2", "ZTITLE1", "ZTITLE"])
        let owner = field(["ZOWNER", "ZACCOUNT2", "ZACCOUNT3", "ZACCOUNT"])
        let parent = field(["ZPARENT", "ZPARENT1"])
        let folder = field(["ZFOLDER", "ZFOLDER1"], alias: "n.")
        let deleted = field(["ZMARKEDFORDELETION", "ZMARKEDFORDELETION1"], safetyFlag: true)
        let noteDeleted = field(["ZMARKEDFORDELETION", "ZMARKEDFORDELETION1"], alias: "n.", safetyFlag: true)
        let folderVisibility: String
        if variants(["ZISHIDDENNOTECONTAINER", "ZISHIDDENNOTECONTAINER1"]).isEmpty {
            // macOS 27 has no hidden flag: only explicitly ordinary, non-smart folders qualify.
            let folderType = field(["ZFOLDERTYPE", "ZFOLDERTYPE1"])
            let otherType = field(["ZFOLDERTYPE", "ZFOLDERTYPE1"], safetyFlag: true)
            let smartQuery = field(["ZSMARTFOLDERQUERYJSON", "ZSMARTFOLDERQUERYJSON1"])
            folderVisibility = "\(folderType) = 0 AND \(otherType) = 0 AND \(smartQuery) IS NULL"
        } else {
            let hidden = field(["ZISHIDDENNOTECONTAINER", "ZISHIDDENNOTECONTAINER1"], safetyFlag: true)
            let folderType = field(["ZFOLDERTYPE", "ZFOLDERTYPE1"], safetyFlag: true, equals: 1)
            folderVisibility = "COALESCE(\(folderType), 0) != 1 AND COALESCE(\(hidden), 0) = 0"
        }
        let identifier = field(["ZIDENTIFIER", "ZIDENTIFIER1"])
        let noteIdentifier = field(["ZIDENTIFIER", "ZIDENTIFIER1"], alias: "n.")
        let locked = field(["ZISPASSWORDPROTECTED", "ZISPASSWORDPROTECTED1"], alias: "n.", safetyFlag: true)
        let modified = field(["ZMODIFICATIONDATE1", "ZMODIFICATIONDATE", "ZMODIFICATIONDATE2"], alias: "n.")
        let snippet = field(["ZSNIPPET", "ZSNIPPET1"], alias: "n.", required: false)
        guard missing.isEmpty else { throw Diagnostic("schema missing: " + Set(missing).sorted().joined(separator: ", ")) }
        var entities: [String: Int64] = [:]
        try rows("SELECT Z_NAME, Z_ENT FROM Z_PRIMARYKEY") { row in
            if let name = string(row, 0) { entities[name] = integer(row, 1) }
        }
        guard let accountEntity = entities["ICAccount"], let folderEntity = entities["ICFolder"],
              let noteEntity = entities["ICNote"] else {
            throw Diagnostic("schema missing entities: " + ["ICAccount", "ICFolder", "ICNote"].filter { entities[$0] == nil }.joined(separator: ", "))
        }
        var storeUUID: String?
        try rows("SELECT Z_UUID FROM Z_METADATA") { storeUUID = string($0, 0) }
        guard let uuid = storeUUID, UUID(uuidString: uuid) != nil else { throw Diagnostic("invalid or missing Z_METADATA.Z_UUID (expected UUID)") }
        func id(_ entity: String, _ pk: Int64) -> String { "x-coredata://\(uuid)/\(entity)/p\(pk)" }
        var accounts: [Int64: Account] = [:]
        try rows("SELECT Z_PK, \(accountName) FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = \(accountEntity) AND COALESCE(\(deleted), 0) = 0") { row in
            if let name = string(row, 1) { accounts[integer(row, 0)] = Account(id: id("ICAccount", integer(row, 0)), name: name) }
        }
        struct RawFolder {
            let pk: Int64; let name: String; let owner: Int64; let parent: Int64
        }
        var rawFolders: [Int64: RawFolder] = [:]
        try rows("""
            SELECT Z_PK, \(folderTitle), \(owner), \(parent) FROM ZICCLOUDSYNCINGOBJECT
            WHERE Z_ENT = \(folderEntity) AND COALESCE(\(deleted), 0) = 0
                AND \(folderVisibility)
                AND COALESCE(\(identifier), '') NOT LIKE 'TrashFolder-%'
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
            let folder = Folder(id: id("ICFolder", pk), name: row.name, path: path, account: account, parentId: parent?.id)
            folders[pk] = folder
            return folder
        }
        for pk in rawFolders.keys { _ = resolve(pk, visited: []) }
        var notes: [Note] = []
        var bodyFailures = Set<String>()
        let formatter = ISO8601DateFormatter()
        try rows("""
            SELECT n.Z_PK, \(noteTitle), \(folder), \(modified), \(snippet), \(locked),
                (SELECT d.ZDATA FROM ZICNOTEDATA d WHERE d.ZNOTE = n.Z_PK ORDER BY d.Z_PK DESC LIMIT 1), \(noteIdentifier)
            FROM ZICCLOUDSYNCINGOBJECT n
            WHERE n.Z_ENT = \(noteEntity) AND COALESCE(\(noteDeleted), 0) = 0
            ORDER BY \(modified) DESC, n.Z_PK
            """) { row in
            // Share/invitation-only rows have no visible, account-owned folder.
            guard let folder = folders[integer(row, 2)], let title = string(row, 1) else { return }
            let locked = integer(row, 5) != 0
            var text: String?
            var searchText: String?
            if !locked, let bytes = sqlite3_column_blob(row, 6) {
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 6)))
                do { text = try NotesBody.decodeChecked(data) }
                catch NotesBody.DecodeFailure.attachment {
                    bodyFailures.insert("ZICNOTEDATA.ZDATA: \(NotesBody.DecodeFailure.attachment)")
                    searchText = NotesBody.decodeIgnoringAttachments(data)
                }
                catch { bodyFailures.insert("ZICNOTEDATA.ZDATA: \((error as? NotesBody.DecodeFailure)?.description ?? "decode failed")") }
            } else if !locked {
                bodyFailures.insert("ZICNOTEDATA.ZDATA: missing body blob")
            }
            let date = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 3))
            notes.append(Note(id: id("ICNote", integer(row, 0)), title: title, folder: folder,
                              modified: formatter.string(from: date), snippet: locked ? "" : (string(row, 4) ?? ""), text: text, identifier: string(row, 7),
                              searchText: searchText))
        }
        return Snapshot(accounts: accounts.values.sorted { $0.id < $1.id },
                        folders: folders.values.sorted { ($0.account.name, $0.path, $0.id) < ($1.account.name, $1.path, $1.id) },
                        notes: notes, bodyFailures: bodyFailures.sorted())
    }
}
