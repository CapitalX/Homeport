import Foundation

/// Hidden Notes folders: `hiddenNoteFolders` in policy.json.
///
/// A hidden folder does not exist as far as a model can tell. It is left out of
/// `notes_folders` and `notes_query`; reading, appending to, moving into or
/// creating in it answers with the same "not found" text as an id that was never
/// valid; and an error that would name it is replaced. This is a guardrail,
/// not a security boundary: anything running as this user can open Notes.app or
/// read the CoreData store directly, and anything that can edit policy.json can
/// lift the gate. What it buys is that no AI client — local or remote — pulls
/// that content into a context window by accident.
///
/// Enforced on EVERY transport. `Auth` only runs for HTTP
/// (`StdioTransport` never calls it), so this deliberately lives at the shared
/// chokepoint in `MCPServer.respondTool` (results, replays and errors) and in
/// front of every id-targeted Apple Event (`requireVisible`). Because the rule
/// is unconditional it needs no caller identity, which is what makes that
/// placement possible at all.
///
/// **Protection is the union of two rules, and both are load-bearing:**
///
/// - **By id** — survives a note being moved or deleted. A deleted note
///   reappears under "Recently Deleted" with a different folder name, where a
///   name-only rule would stop matching it for the 30 days before it purges.
/// - **By the folder on the result** — catches a note the external service
///   wrote since the last refresh, closing the window a pure id set would leave
///   open.
///
/// Neither alone is sufficient; together they fail safe in both directions.
///
/// `hiddenNoteFolders.local` is parsed and reported but has no effect yet: it
/// is the switch for a future local model that may see these folders.
enum NoteGuard {

    private static let cache = ProtectedNotesCache { folders in
        // Privacy refresh must never issue Apple Events or reserve the Notes lane.
        guard let snapshot = NotesDatabase.shared.available() else { return nil }
        return Set(snapshot.notes.filter {
            matches(folder: $0.folder.path, blocked: folders) || folders.contains($0.folder.id)
        }.map(\.id))
    }

    static var hiddenFolders: [String] { Auth.policy().hiddenNotes.folders }
    static var isActive: Bool { !hiddenFolders.isEmpty }

    static func warm() { cache.refresh(blocked: hiddenFolders) }

    static func register(id: String) { cache.register(id: id) }

    /// What a hidden note or folder answers: the same text as an id that never
    /// existed, so the reply does not distinguish "hidden" from "gone".
    static let notFoundError = "Not found. Use notes_folders and notes_query for current folder names and note ids."

    static func isHidden(folder: String?) -> Bool {
        guard let folder else { return false }
        return matches(folder: folder, blocked: hiddenFolders)
    }

    /// A folder matches a policy entry by exact name, by path, or by being
    /// inside a matched folder.
    static func matches(folder: String, blocked: [String]) -> Bool {
        blocked.contains { folder == $0 || folder.hasPrefix($0 + "/") }
            || folder.split(separator: "/").contains { blocked.contains(String($0)) }
    }

    /// Fails closed: while the hidden set cannot be built, an id cannot be
    /// shown to be outside it.
    static func isHidden(id: String?) -> Bool {
        guard isActive, let id else { return false }
        return cache.isProtected(id: id, blocked: hiddenFolders)
    }

    /// True when a result should be withheld, by either rule.
    static func isHidden(id: String?, folder: String?) -> Bool {
        isHidden(folder: folder) || isHidden(id: id)
    }

    /// For id-targeted reads and writes: a hidden note is "not found" before
    /// any Apple Event runs, so nothing is written there and nothing echoes back.
    static func requireVisible(noteId: String) throws {
        guard isActive else { return }
        if let snapshot = NotesDatabase.shared.available(),
           let note = snapshot.notes.first(where: { $0.id == noteId }) {
            if isHidden(folder: note.folder.path) || hiddenFolders.contains(note.folder.id) {
                throw ToolError(notFoundError)
            }
            return
        }
        if isHidden(id: noteId) { throw ToolError(notFoundError) }
    }

    // MARK: - Response filtering

    /// Scrub a tool result before it reaches the wire.
    ///
    /// Applied at the single chokepoint in `MCPServer.respondTool`, AND on the
    /// idempotency replay path — a replay returns a cached value without ever
    /// entering the handler, so a filter placed only after the handler would
    /// be skipped exactly when a stale hidden-folder body is served.
    static func filter(tool: String, args: JSONObject, value: Any) -> Any {
        filter(tool: tool, args: args, value: value, hiddenFolders: hiddenFolders,
               isHiddenId: { isHidden(id: $0) }, registerId: { register(id: $0) })
    }

    /// Pure response decision, also exercised with synthetic database rows.
    static func filter(tool: String, args: JSONObject, value: Any, hiddenFolders: [String],
                       isHiddenId: (String) -> Bool, registerId: (String) -> Void = { _ in }) -> Any {
        guard !hiddenFolders.isEmpty, var out = value as? JSONObject else { return value }
        func hidden(folder: String?) -> Bool { folder.map { matches(folder: $0, blocked: hiddenFolders) } ?? false }
        func hidden(_ row: JSONObject) -> Bool {
            // App fallback knows the leaf name only. A path policy cannot be
            // verified from that, so it must withhold content rather than guess.
            (row.string("folderPath") == nil && hiddenFolders.contains { $0.contains("/") || $0.contains("\\") })
                || hidden(folder: row.string("folder")) || hidden(folder: row.string("folderPath"))
                || (row.string("id").map(isHiddenId) ?? false)
        }
        let notFound: JSONObject = ["notFound": true, "message": notFoundError]

        switch tool {
        case "notes_query":
            // Removed, not marked: a hidden note leaves no count behind.
            guard let notes = out["notes"] as? [JSONObject] else { return out }
            let kept = notes.filter { !hidden($0) }
            out["notes"] = kept
            out["count"] = kept.count

        case "notes_folders":
            guard let folders = out["folders"] as? [JSONObject] else { return out }
            out["folders"] = folders.filter { !hidden(folder: $0.string("folder")) && !hidden(folder: $0.string("folderPath")) }

        case "notes_read", "notes_attachments":
            // Content may already be in memory; the guard prevents it leaving
            // the process on fresh results and idempotency replays alike.
            if hidden(out) {
                var denied = notFound
                denied["id"] = out.string("id") ?? ""
                return denied
            }

        case "notes_create", "notes_append", "notes_update":
            // The store refuses these before any Apple Event; this is the net
            // under it, so a receipt can never name a hidden folder. The id is
            // retained so the note stays hidden wherever it goes next.
            for key in ["created", "note"] {
                guard let receipt = out[key] as? JSONObject else { continue }
                if hidden(receipt) || hidden(folder: args.string("folder")) {
                    if let id = receipt.string("id") { registerId(id) }
                    return notFound
                }
            }

        default:
            return out
        }
        return out
    }

    // MARK: - Error filtering

    /// Scrub an error message before it reaches the wire.
    ///
    /// Errors are text, not a result object, so `filter` cannot see them -- and
    /// an AppleScript failure can echo a note's title or folder straight back
    /// ("Can't get note \"...\""). Rather than trust every error site to phrase
    /// itself safely, any Notes-touching call that involves a hidden note or
    /// folder has its error replaced with the ordinary not-found text.
    static func scrubError(tool: String, args: JSONObject, message: String) -> String {
        // This fixed, content-free refusal must never enumerate Notes for an id.
        guard message != NotesLane.busyMessage else { return message }
        guard isActive else { return message }
        let out = scrubError(tool: tool, args: args, message: message,
                             hiddenFolders: hiddenFolders, isHiddenId: { isHidden(id: $0) })
        if out != message { Log.warn("noteguard: error details withheld by policy") }
        return out
    }

    /// The decision, separated from policy and Notes so it can be tested.
    static func scrubError(tool: String, args: JSONObject, message: String,
                           hiddenFolders: [String], isHiddenId: (String) -> Bool) -> String {
        guard !hiddenFolders.isEmpty, tool.hasPrefix("notes_") else { return message }
        // Defensively scrub hidden folder and id references, including nested arguments.
        let folderKeys = ["folder", "to", "fromFolder", "parent", "path", "name"]
        var folderRefs = folderKeys.compactMap { args.string($0) } + (args.stringArray("paths") ?? [])
        var noteIds = [args.string("id"), args.string("noteId")].compactMap { $0 } + (args.stringArray("ids") ?? [])
        for case let entry as JSONObject in args.array("moves") ?? [] {
            folderRefs += ["to", "fromFolder"].compactMap { entry.string($0) }
            noteIds += entry.stringArray("ids") ?? []
        }
        let namesHiddenFolder = folderRefs.contains { matches(folder: $0, blocked: hiddenFolders) }
        let namesHiddenNote = noteIds.contains(where: isHiddenId)
        // Fails safe: an error that so much as mentions a hidden folder by
        // name is replaced, even when the arguments did not point there.
        let mentionsHiddenFolder = hiddenFolders.contains { message.contains($0) }
        guard namesHiddenFolder || namesHiddenNote || mentionsHiddenFolder else { return message }
        return notFoundError
    }
}

/// Nonblocking privacy cache. Unknown, expired and failed enumerations all deny
/// reads. Retain registered/historical ids so moves cannot lift protection.
final class ProtectedNotesCache {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "dev.homeport.bridge.note-privacy")
    private let load: ([String]) -> Set<String>?
    private let ttl: TimeInterval
    private let now: () -> Date
    private var ids = Set<String>()
    private var policy: [String]?
    private var builtAt: Date?
    private var succeeded = false
    private var refreshing = false

    init(ttl: TimeInterval = 60, now: @escaping () -> Date = Date.init, load: @escaping ([String]) -> Set<String>?) {
        self.ttl = ttl
        self.now = now
        self.load = load
    }

    func refresh(blocked: [String]) {
        guard !blocked.isEmpty else { return }
        lock.lock()
        let fresh = policy == blocked && builtAt.map { now().timeIntervalSince($0) < ttl } == true
        guard !fresh, !refreshing else { lock.unlock(); return }
        refreshing = true
        lock.unlock()
        queue.async {
            let result = self.load(blocked)
            self.lock.lock(); defer { self.lock.unlock() }
            if let result { self.ids.formUnion(result) }
            self.policy = blocked
            self.builtAt = self.now()
            self.succeeded = result != nil
            self.refreshing = false
        }
    }

    func register(id: String) {
        lock.lock(); defer { lock.unlock() }
        ids.insert(id)
    }

    func isProtected(id: String, blocked: [String]) -> Bool {
        guard !blocked.isEmpty else { return false }
        refresh(blocked: blocked)
        lock.lock(); defer { lock.unlock() }
        guard succeeded, policy == blocked,
              builtAt.map({ now().timeIntervalSince($0) < ttl }) == true else { return true }
        return ids.contains(id)
    }
}
