import Foundation

/// Reorganizing Notes: moving notes between folders and shaping the folder
/// tree. Moves only -- nothing here deletes a note or a folder (see `move`
/// for why folders are never deleted by script).
///
/// Moves batch targeted mutation events into one script per destination.
/// Snapshot metadata supplies note titles; live folder ancestry gates each move.
enum NotesOrganize {

    /// Most ids one destination takes per call. Each move is ~50ms inside
    /// Notes, so this stays well inside the 45s Apple Event bound.
    static let maxPerCall = 200

    /// Folders no tool here may rename, move, delete, or move notes into or
    /// out of. Read-blocked folders: moving a note out would make it readable,
    /// renaming one would lift the block (the rule is by name). Recently
    /// Deleted: moving into it is a delete. Notes: the account default.
    static func isOffLimits(_ folder: NoteFolder, blocked: [String]) -> Bool {
        isOffLimits(path: folder.path, blocked: blocked)
    }

    static func isOffLimits(path: String, blocked: [String]) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        if parts.contains(where: blocked.contains) || blocked.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return true }
        return parts.first == "Recently Deleted"
    }

    static let fixedFolders: Set<String> = ["Notes", "Recently Deleted"]

    static func validateFolderChange(_ folder: NoteFolder, in folders: [NoteFolder], blocked: [String]) throws {
        let subtree = folders.filter {
            $0.account == folder.account && ($0.id == folder.id || $0.path.hasPrefix(folder.path + "/"))
        }
        guard !isOffLimits(folder, blocked: blocked),
              !(folder.parentId == nil && fixedFolders.contains(folder.name)),
              !subtree.contains(where: { isOffLimits($0, blocked: blocked) }),
              !blocked.contains(where: { $0.hasPrefix(folder.path + "/") }) else {
            throw ToolError("A reserved or read-blocked folder, or its parent, cannot be renamed or moved.")
        }
    }

    // MARK: - Moving notes

    struct MoveResult {
        var moved: [JSONObject] = []
        var failed: [JSONObject] = []
    }

    static func moveNotes(ids: [String], to dest: NoteFolder, blocked: [String]) throws -> MoveResult {
        let snapshot = NotesDatabase.shared.available()
        guard snapshot != nil || !NoteGuard.isActive else {
            throw ToolError("Cannot resolve read-blocked Notes policy without a database snapshot. Nothing was moved.")
        }
        return try moveNotes(ids: ids, to: dest, blocked: blocked, snapshot: snapshot,
                             write: { try NotesStore.run($0) })
    }

    private static func fallbackMove(ids: [String], to dest: NoteFolder, blocked: [String],
                                     write: (String) throws -> NSAppleEventDescriptor) throws -> MoveResult {
        guard blocked.isEmpty else {
            throw ToolError("Cannot resolve read-blocked Notes policy without a database snapshot. Nothing was moved.")
        }
        defer { NotesStore.invalidateAfterWrite() }
        let sep = NotesStore.quote(NotesStore.separator)
        let rs = NotesStore.quote(NotesStore.recordSeparator)
        let idList = "{" + ids.map(NotesStore.quote).joined(separator: ", ") + "}"
        // Check both live paths before reading a title or moving anything.
        let source = """
        \(liveFolderGuard)
        tell application "Notes"
            set blocked to \(blockedList(blocked))
            set dest to folder id \(NotesStore.quote(dest.id))
            set out to ""
            repeat with nid in \(idList)
                set nidv to contents of nid
                try
                    set n to note id nidv
                    set src to container of n
                    if my folderIsOffLimits(src, blocked) or my folderIsOffLimits(dest, blocked) then
                        set out to out & nidv & \(sep) & "blocked" & \(sep) & "" & \(sep) & "" & \(rs)
                    else
                        set srcName to name of src
                        set t to name of n
                        move n to dest
                        set out to out & nidv & \(sep) & "moved" & \(sep) & t & \(sep) & srcName & \(rs)
                    end if
                on error
                    set out to out & nidv & \(sep) & "error" & \(sep) & "Notes could not move this note." & \(sep) & "" & \(rs)
                end try
            end repeat
            return out
        end tell
        """
        var result = MoveResult()
        for f in try NotesStore.split(write(source)) where f.count >= 4 {
            switch f[1] {
            case "moved":
                result.moved.append(["id": f[0], "title": f[2], "from": f[3]])
            case "blocked":
                result.failed.append(["id": f[0], "reason": "in a read-blocked folder; left in place"])
            default:
                result.failed.append(["id": f[0], "reason": f[2]])
            }
        }
        return result
    }

    /// Resolve metadata from the snapshot, then recheck live ancestry before each mutation.
    /// One move event per note, batched into one script per destination.
    static func moveNotes(ids: [String], to dest: NoteFolder, blocked: [String],
                          snapshot: NotesDatabase.Snapshot?,
                          write: (String) throws -> NSAppleEventDescriptor) throws -> MoveResult {
        guard !isOffLimits(dest, blocked: blocked) else { throw ToolError("Destination folder is off limits.") }
        guard let snapshot else { return try fallbackMove(ids: ids, to: dest, blocked: blocked, write: write) }
        let notes = try moveTargets(ids: ids, snapshot: snapshot, blocked: blocked)
        let byID = Dictionary(notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        defer { NotesStore.invalidateAfterWrite() }
        let response = try write(moveScript(ids: notes.map(\.id), destinationID: dest.id, blocked: blocked))
        return moveResult(ids: ids, notes: byID, response: response)
    }

    static func moveTargets(ids: [String], snapshot: NotesDatabase.Snapshot, blocked: [String]) throws -> [NotesDatabase.Note] {
        let byID = Dictionary(uniqueKeysWithValues: snapshot.notes.map { ($0.id, $0) })
        return try ids.map { id -> NotesDatabase.Note in
            guard let note = byID[id] else { throw ToolError("Note not found. Refresh notes_query before moving.") }
            guard !isOffLimits(path: note.folder.path, blocked: blocked) else {
                throw ToolError("One or more notes is read-blocked. Nothing was moved.")
            }
            return note
        }
    }

    private static func moveResult(ids: [String], notes byID: [String: NotesDatabase.Note],
                                   response: NSAppleEventDescriptor) -> MoveResult {
        var result = MoveResult()
        for row in NotesStore.split(response) where row.count == 2 {
            guard let note = byID[row[0]] else { continue }
            if row[1] == "moved" {
                result.moved.append(["id": note.id, "title": note.title, "from": note.folder.name])
            } else {
                result.failed.append(["id": note.id, "reason": "Notes could not move this note."])
            }
        }
        // Never turn an incomplete app reply into a successful empty move.
        let returned = Set((result.moved + result.failed).compactMap { $0.string("id") })
        for id in ids where !returned.contains(id) {
            result.failed.append(["id": id, "reason": "Move outcome unknown; check the destination before retrying."])
        }
        return result
    }

    static func moveScript(ids: [String], destinationID: String, blocked: [String]) -> String {
        let list = "{" + ids.map(NotesStore.quote).joined(separator: ", ") + "}"
        return """
        \(liveFolderGuard)
        tell application "Notes"
            set blocked to \(blockedList(blocked))
            set out to ""
            repeat with nid in \(list)
                set nidv to contents of nid
                try
                    set n to note id nidv
                    set dest to folder id \(NotesStore.quote(destinationID))
                    if my folderIsOffLimits(container of n, blocked) or my folderIsOffLimits(dest, blocked) then
                        set outcome to "blocked"
                    else
                        move n to dest
                        set outcome to "moved"
                    end if
                on error
                    set outcome to "error"
                end try
                set out to out & nidv & \(NotesStore.quote(NotesStore.separator)) & outcome & \(NotesStore.quote(NotesStore.recordSeparator))
            end repeat
            return out
        end tell
        """
    }

    private static func blockedList(_ blocked: [String]) -> String {
        "{" + blocked.map(NotesStore.quote).joined(separator: ", ") + "}"
    }

    /// Used by both move paths. Unknown containers, missing parents and excessive
    /// depth deny the move; only reaching an account proves the complete path.
    static let liveFolderGuard = """
    on folderIsOffLimits(targetFolder, blocked)
        tell application "Notes"
            try
                set currentFolder to targetFolder
                set folderPath to ""
                repeat 64 times
                    if class of currentFolder is not folder then return true
                    set folderName to name of currentFolder
                    set folderID to id of currentFolder
                    -- shortcut: ambiguous literal separators deny moves; add escaped-path support if needed.
                    if folderName is "" or folderName contains "/" or folderName contains "\\\\" then return true
                    considering case
                        if folderName is in blocked or folderID is in blocked then return true
                    end considering
                    if folderPath is "" then
                        set folderPath to folderName
                    else
                        set folderPath to folderName & "/" & folderPath
                    end if
                    set parentFolder to container of currentFolder
                    if class of parentFolder is account then
                        considering case
                            if folderName is "Recently Deleted" then return true
                            repeat with rule in blocked
                                set rulePath to contents of rule
                                if folderPath is rulePath or folderPath starts with (rulePath & "/") then return true
                            end repeat
                        end considering
                        return false
                    end if
                    set currentFolder to parentFolder
                end repeat
            on error
                return true
            end try
        end tell
        return true
    end folderIsOffLimits
    """

    /// Ids of the notes directly inside one folder (not its subfolders).
    static func noteIds(in folder: NoteFolder) throws -> [String] {
        if let snapshot = NotesDatabase.shared.available() {
            return snapshot.notes.filter { $0.folder.id == folder.id }.map(\.id)
        }
        let rs = NotesStore.quote(NotesStore.recordSeparator)
        let source = """
        tell application "Notes"
            set out to ""
            repeat with n in (notes of folder id \(NotesStore.quote(folder.id)))
                set out to out & (id of n) & \(rs)
            end repeat
            return out
        end tell
        """
        return try NotesStore.run(source).stringValue?
            .components(separatedBy: NotesStore.recordSeparator)
            .filter { !$0.isEmpty } ?? []
    }

    // MARK: - Folders

    private static func defaultAccount(_ folders: [NoteFolder], _ account: String?) -> String {
        if let account, !account.isEmpty { return account }
        let accounts = Set(folders.map(\.account))
        return accounts.contains("iCloud") ? "iCloud" : (accounts.sorted().first ?? "iCloud")
    }

    /// Make a folder at the top of `account` or inside `parentId`.
    private static func makeFolder(name: String, parentId: String?, account: String) throws -> String {
        let container = parentId.map { "folder id \(NotesStore.quote($0))" }
            ?? "account \(NotesStore.quote(account))"
        let source = """
        tell application "Notes"
            set nf to make new folder at \(container) with properties {name:\(NotesStore.quote(name))}
            return id of nf
        end tell
        """
        defer { NotesStore.invalidateAfterWrite() }
        guard let id = try NotesStore.run(source).stringValue, !id.isEmpty else {
            throw ToolError("Notes did not return the new folder \(name).")
        }
        return id
    }

    /// Like `mkdir -p`: creates whatever part of the path is missing.
    /// Returns the final folder and how many folders were made.
    static func ensure(path: String, account: String?, blocked: [String], knownFolders: [NoteFolder]? = nil) throws -> (NoteFolder, Int) {
        let parts = try NoteFolders.components(path)
        if isOffLimits(path: parts.joined(separator: "/"), blocked: blocked) {
            throw ToolError("Folder paths through a read-blocked folder or Recently Deleted are off limits.")
        }
        var folders = try knownFolders ?? NoteFolders.all()
        let acct = defaultAccount(folders, account)
        var parent: NoteFolder?
        var made = 0
        for name in parts {
            let existing = folders.first {
                $0.account == acct && $0.name == name && $0.parentId == parent?.id
            }
            if let existing { parent = existing; continue }
            let id = try makeFolder(name: name, parentId: parent?.id, account: acct)
            made += 1
            let p = parent.map { $0.path + "/" + name } ?? name
            let f = NoteFolder(id: id, name: name, account: acct, parentId: parent?.id, path: p, noteCount: 0)
            folders.append(f)
            parent = f
        }
        if made > 0 { NoteFolders.invalidate() }
        return (parent!, made)
    }

    static func rename(_ folder: NoteFolder, to name: String) throws {
        defer { NotesStore.invalidateAfterWrite() }
        let source = """
        tell application "Notes"
            set name of folder id \(NotesStore.quote(folder.id)) to \(NotesStore.quote(name))
        end tell
        """
        _ = try NotesStore.run(source)
        NoteFolders.invalidate()
    }

    /// Move a folder (and everything in it) under `parent`, or to the top of
    /// its account when `parent` is nil.
    ///
    /// Rebuilds rather than using Notes' own `move folder`: makes the folder
    /// at the destination, moves its notes, and moves each subfolder the same
    /// way. The old, now-empty folder is LEFT IN PLACE and reported in
    /// `oldFolderLeft` for the owner to remove in the Notes app.
    ///
    /// Never `move folder ...` or `delete <folder>` by script. On macOS 27
    /// (measured 2026-10-06) both report success, then the folder lingers as a
    /// ghost: an empty folder moved that way vanished from both places, a
    /// deleted one kept appearing in `folders of acct`, and any `count of
    /// notes` on the ghost stalls until the 45s timeout -- across Notes
    /// restarts -- which made every folder listing time out.
    static func move(_ folder: NoteFolder, under parent: NoteFolder?, blocked: [String]) throws -> JSONObject {
        let snapshot = NotesDatabase.shared.available()
        let folders = try snapshot.map(NoteFolders.from) ?? NoteFolders.all()
        try validateFolderChange(folder, in: folders, blocked: blocked)
        return try rebuild(folder, under: parent, blocked: blocked, folders: folders, snapshot: snapshot)
    }

    private static func rebuild(_ folder: NoteFolder, under parent: NoteFolder?, blocked: [String],
                                folders: [NoteFolder], snapshot: NotesDatabase.Snapshot?) throws -> JSONObject {
        if let parent, parent.id == folder.id || parent.path.hasPrefix(folder.path + "/") {
            throw ToolError("Cannot move \(folder.path) inside itself.")
        }
        let target = parent.map { $0.path + "/" + folder.name } ?? folder.name

        let (dest, _) = try ensure(path: target, account: folder.account, blocked: blocked, knownFolders: folders)
        var movedNotes = 0
        var failed: [JSONObject] = []
        let ids = try snapshot.map { $0.notes.filter { $0.folder.id == folder.id }.map(\.id) } ?? noteIds(in: folder)
        for chunk in stride(from: 0, to: ids.count, by: maxPerCall).map({ Array(ids[$0..<min($0 + maxPerCall, ids.count)]) }) {
            let r: MoveResult
            if let snapshot {
                r = try moveNotes(ids: chunk, to: dest, blocked: blocked, snapshot: snapshot,
                                  write: { try NotesStore.run($0) })
            } else {
                r = try moveNotes(ids: chunk, to: dest, blocked: blocked)
            }
            movedNotes += r.moved.count
            failed += r.failed
        }
        let children = folders.filter { $0.parentId == folder.id }
        var descendants: [JSONObject] = []
        for child in children {
            let result = try rebuild(child, under: dest, blocked: blocked, folders: folders + [dest], snapshot: snapshot)
            movedNotes += result.int("notesMoved") ?? 0
            failed += result["failed"] as? [JSONObject] ?? []
            descendants.append(result)
        }
        NoteFolders.invalidate()
        var out: JSONObject = ["folder": folder.name, "path": dest.path, "method": "rebuilt",
                               "notesMoved": movedNotes, "oldFolderLeft": folder.path]
        if !failed.isEmpty { out["failed"] = failed }
        if !descendants.isEmpty { out["children"] = descendants }
        return out
    }
}
