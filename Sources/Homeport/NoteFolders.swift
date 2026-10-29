import Foundation

/// One Notes folder, with its place in the tree.
struct NoteFolder: Equatable {
    let id: String
    let name: String
    let account: String
    /// nil for a folder at the top of its account.
    let parentId: String?
    /// "Projects/Ideas" -- names joined by `/` from the account root.
    let path: String
    let noteCount: Int?

    var json: JSONObject {
        var o: JSONObject = ["id": id, "folder": name, "path": path, "account": account]
        o["folderPath"] = path
        o["noteCount"] = noteCount as Any? ?? NSNull()
        if noteCount == nil { o["noteCountUnavailable"] = true }
        if let parentId { o["parentId"] = parentId }
        return o
    }
}

/// The folder tree, and name/path resolution against it.
///
/// Nested folders are why this exists. `folder "X"` and `(folders of acct)
/// whose name is "X"` only reliably see the top level, so a note filed into a
/// subfolder by name could silently land in a same-named top-level folder or
/// fail. Everything that targets a folder now resolves it here to a concrete
/// `folder id`, which is unambiguous at any depth.
enum NoteFolders {

    // MARK: - Pure tree building (tested)

    /// One raw row from the enumeration script.
    struct Row: Equatable {
        let account: String
        let id: String
        let name: String
        let parentId: String?
        let noteCount: Int?
    }

    /// Dedupe and attach paths.
    ///
    /// The enumeration walks `folders of acct` and then `folders of f` for each
    /// folder. Whether Notes flattens `folders of acct` to include nested
    /// folders has varied, so a nested folder may arrive twice: once with no
    /// parent (from the account listing) and once with its real parent. The
    /// row WITH a parent wins; that makes the result correct either way.
    static func build(_ rows: [Row]) -> [NoteFolder] {
        var byId: [String: Row] = [:]
        var order: [String] = []
        for row in rows {
            if let existing = byId[row.id] {
                if existing.parentId == nil, row.parentId != nil { byId[row.id] = row }
            } else {
                byId[row.id] = row
                order.append(row.id)
            }
        }
        func path(_ id: String, depth: Int = 0) -> String {
            guard let row = byId[id] else { return "" }
            // A cycle is impossible in Notes; the depth cap keeps a corrupt
            // answer from hanging the one serial queue anyway.
            guard depth < 32, let parent = row.parentId, byId[parent] != nil else { return row.name }
            return path(parent, depth: depth + 1) + "/" + row.name
        }
        return order.compactMap { id in
            guard let row = byId[id] else { return nil }
            return NoteFolder(id: row.id, name: row.name, account: row.account,
                              parentId: row.parentId.flatMap { byId[$0] != nil ? $0 : nil },
                              path: path(id), noteCount: row.noteCount)
        }
    }

    /// Find one folder by path ("Projects/Ideas") or bare name ("Ideas").
    ///
    /// A bare name must be unique; when it is not, the error lists the paths so
    /// the caller can pick one instead of guessing.
    static func resolve(_ ref: String, account: String?, in folders: [NoteFolder]) throws -> NoteFolder {
        let wanted = ref.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let pool = account.map { a in folders.filter { $0.account == a } } ?? folders
        if let byID = pool.first(where: { $0.id == ref }) { return byID }
        let candidates = pool.filter { wanted.contains("/") ? $0.path == wanted : $0.name == wanted }
        if candidates.count == 1 { return candidates[0] }
        if candidates.count > 1 {
            let paths = candidates.map { "\($0.path) (\($0.account))" }.joined(separator: ", ")
            throw ToolError("More than one folder matches \(ref): \(paths). Use the full path, or pass `account`.")
        }
        let leaf = wanted.split(separator: "/").last.map(String.init) ?? wanted
        let near = pool.filter {
            $0.name.lowercased().contains(leaf.lowercased()) || leaf.lowercased().contains($0.name.lowercased())
        }.map(\.path)
        throw ToolError("No folder \(ref)."
            + (near.isEmpty ? " Use notes_folders to list them." : " Did you mean: \(near.joined(separator: ", "))?"))
    }

    /// Split "A/B/C" into components, rejecting empty ones.
    static func components(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty, !parts.contains(where: \.isEmpty) else {
            throw ToolError("Folder path \"\(path)\" has an empty part. Write it like \"Projects/Ideas\".")
        }
        return parts
    }

    // MARK: - Enumeration (cached)

    /// Folder lookups happen on every targeted query, create and move. The
    /// tree only changes when someone adds or renames a folder, so cache it
    /// briefly and drop the cache on every folder write made here.
    private static var cache: (at: Date, folders: [NoteFolder])?
    private static let ttl: TimeInterval = 30
    private static let lock = NSLock()

    static func invalidate() {
        lock.lock(); cache = nil; lock.unlock()
    }

    /// The tree without note counts -- cheap enough to run for every lookup.
    static func all() throws -> [NoteFolder] {
        if let snapshot = NotesDatabase.shared.available() { return from(snapshot) }
        lock.lock()
        if let cache, Date().timeIntervalSince(cache.at) < ttl {
            let hit = cache.folders; lock.unlock(); return hit
        }
        lock.unlock()
        let fresh = try enumerate(withCounts: false)
        lock.lock(); cache = (Date(), fresh); lock.unlock()
        return fresh
    }

    static func resolve(_ ref: String, account: String? = nil) throws -> NoteFolder {
        do {
            return try resolve(ref, account: account, in: try all())
        } catch {
            // One retry against a fresh tree: a folder made on the phone a
            // moment ago is not in a 30s-old cache.
            invalidate()
            return try resolve(ref, account: account, in: try all())
        }
    }

    /// Adapt the immutable snapshot to the private folder-tree response shape.
    static func from(_ snapshot: NotesDatabase.Snapshot) -> [NoteFolder] {
        let counts = Dictionary(grouping: snapshot.notes, by: { $0.folder.id }).mapValues(\.count)
        return snapshot.folders.map {
            NoteFolder(id: $0.id, name: $0.name, account: $0.account.name,
                       parentId: $0.parentId, path: $0.path, noteCount: counts[$0.id] ?? 0)
        }
    }

    /// Fall back to a breadth-first app walk, without costly per-folder counts.
    static func enumerate(withCounts: Bool) throws -> [NoteFolder] {
        if let snapshot = NotesDatabase.shared.available() { return from(snapshot) }
        let sep = NotesStore.quote(NotesStore.separator)
        let rs = NotesStore.quote(NotesStore.recordSeparator)
        let count = "\"\""
        let source = """
        tell application "Notes"
            set out to ""
            repeat with acct in accounts
                set acctName to name of acct
                set queue to {}
                repeat with f in (folders of acct)
                    set end of queue to {contents of f, ""}
                end repeat
                set i to 1
                repeat while i is less than or equal to (count of queue)
                    set pair to item i of queue
                    set f to item 1 of pair
                    set pid to item 2 of pair
                    -- One unreadable folder (a stale reference Notes has not
                    -- dropped yet) must not hide the whole tree.
                    try
                        set fid to id of f
                        set fname to name of f
                        set cnt to \(count)
                        set out to out & acctName & \(sep) & fid & \(sep) & fname & \(sep) & pid & \(sep) & cnt & \(rs)
                        repeat with sf in (folders of f)
                            set end of queue to {contents of sf, fid}
                        end repeat
                    end try
                    set i to i + 1
                end repeat
            end repeat
            return out
        end tell
        """
        let rows = try NotesStore.split(NotesStore.run(source)).compactMap { f -> Row? in
            guard f.count >= 5 else { return nil }
            return Row(account: f[0], id: f[1], name: f[2],
                       parentId: f[3].isEmpty ? nil : f[3],
                       noteCount: withCounts ? Int(f[4]) : nil)
        }
        return build(rows)
    }
}
