import Foundation

/// Database reads with an in-process AppleScript fallback. Writes always go
/// through Notes.app so its sync and validation rules remain authoritative.
enum NotesStore {

    /// Apple Events failures are opaque by default (`-1743` is just "not
    /// authorized"), so translate the ones users actually hit.
    /// Run an Apple Event against Notes.
    ///
    /// `retryOnTimeout` is opt-in and must ONLY be set for reads. A
    /// notes_query immediately followed by a notes_read fails with -1712 about
    /// one time in three -- Notes does not reliably accept a second script right
    /// after the first -- and retrying a read is free because it is idempotent.
    /// Retrying a CREATE on a timeout would risk writing the note twice, since a
    /// timed-out write may well have landed. That is the whole reason
    /// idempotencyKey exists, and it is not something to paper over here.
    /// Serialises Apple Events to Notes against each other — and ONLY against
    /// each other.
    ///
    /// These calls used to be ordered by the one shared dispatch queue, which
    /// also orders every EventKit read. That coupling is what made a slow Notes
    /// call a whole-service outage: the first event after a daemon start times
    /// out at 45s and retries twice, so warming Notes blocked reminder and
    /// calendar queries for up to three minutes even though they touch a
    /// completely different subsystem. Notes needs to be serial with Notes;
    /// it has no business serialising with EventKit.
    private static let appleEventLock = NSLock()

    private static func run(_ source: String, retryOnTimeout: Bool = false) throws -> NSAppleEventDescriptor {
        appleEventLock.lock(); defer { appleEventLock.unlock() }
        do {
            return try runOnce(source)
        } catch let error as ToolError where retryOnTimeout && error.message.contains("Timed out") {
            // Reads are idempotent, so retrying costs nothing but time. Writes
            // deliberately never reach here: retrying a create after a timeout
            // is the duplication risk idempotencyKey exists to prevent.
            Log.warn("notes: timed out, retrying (read is idempotent)")
            for attempt in 1...2 {
                Thread.sleep(forTimeInterval: 0.5 * Double(attempt))
                if let ok = try? runOnce(source) { return ok }
            }
            throw error
        }
    }

    /// Notes does not reliably accept a second Apple Event fired immediately
    /// after the previous one returns -- it fails -1712 about one time in three
    /// under back-to-back calls. Waiting out a 45s timeout and retrying is a
    /// very expensive way to discover that, so keep a minimum gap between
    /// scripts instead. Everything here is serialized on one queue already, so
    /// this costs at most 150ms on consecutive Notes calls and nothing at all
    /// on an isolated one.
    private static var lastCallEnded: Date?
    private static let minimumGap: TimeInterval = 0.15

    private static func runOnce(_ source: String) throws -> NSAppleEventDescriptor {
        if let last = lastCallEnded {
            let since = Date().timeIntervalSince(last)
            if since < minimumGap { Thread.sleep(forTimeInterval: minimumGap - since) }
        }
        defer { lastCallEnded = Date() }
        // Bound every Apple Event to Notes.
        //
        // NSAppleScript blocks the calling thread until the event returns, and
        // the HTTP transport runs every tool call on ONE serial queue -- so a
        // Notes call that never comes back wedges the whole daemon for every
        // device, not just its own request. This is not hypothetical: the first
        // notes_folders after a reboot has to launch Notes.app and exceeded a
        // 120s client timeout, while the same call takes ~1.2s once Notes is
        // running. AppleScript's own default is two minutes; 45s is generous
        // enough for a cold launch and bounded enough to fail loudly instead.
        let bounded = """
        with timeout of 45 seconds
        \(source)
        end timeout
        """
        guard let script = NSAppleScript(source: bounded) else {
            throw ToolError("Could not compile the Notes script.")
        }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        guard let error else { return result }

        let code = (error[NSAppleScript.errorNumber] as? Int) ?? 0
        let message = (error[NSAppleScript.errorMessage] as? String) ?? "unknown AppleScript error"
        switch code {
        case -1743:
            throw ToolError(
                "Not authorized to control Notes. Approve it in System Settings > Privacy & Security > " +
                "Automation, under this binary, then retry.")
        case -600, -609:
            throw ToolError("Notes is not running and could not be launched.")
        case -1712:
            throw ToolError(
                "Timed out talking to Notes after 45s. If this is the first call since a reboot, "
                + "Notes.app was still launching -- retry once. If it keeps timing out, open "
                + "Notes.app manually and check it is not stuck on a sync or upgrade prompt.")
        default:
            throw ToolError("Notes scripting failed (\(code)): \(message)")
        }
    }

    /// Escapes a Swift string for embedding in an AppleScript string literal.
    /// Notes bodies are user text and routinely contain quotes and apostrophes;
    /// without this a single `"` silently truncates the script.
    static func quote(_ value: String) -> String {
        var escaped = ""
        for character in value.unicodeScalars {
            switch character {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default: escaped.unicodeScalars.append(character)
            }
        }
        return "\"\(escaped)\""
    }

    /// Records are returned as newline-separated fields with a sentinel
    /// separator, which survives titles containing commas far better than
    /// AppleScript's own list coercion.
    private static let separator = "\u{001F}"
    private static let recordSeparator = "\u{001E}"

    private static func split(_ descriptor: NSAppleEventDescriptor) -> [[String]] {
        guard let raw = descriptor.stringValue, !raw.isEmpty else { return [] }
        return raw.components(separatedBy: recordSeparator)
            .filter { !$0.isEmpty }
            .map { $0.components(separatedBy: separator) }
    }

    // MARK: - Reads

    /// Preserve the old path only when the database is unavailable. A body
    /// decoding failure falls back for that note, never for the whole library.
    static func search(query: String?, folder: String?, limit: Int, searchBody: Bool) throws -> [JSONObject] {
        if let snapshot = NotesDatabase.shared.available() {
            return try search(snapshot: snapshot, query: query, folder: folder, limit: limit,
                              searchBody: searchBody, readBody: { try bodyUsingApp(id: $0, html: false) })
        }
        return try searchUsingApp(query: query, folder: folder, limit: limit, searchBody: searchBody)
    }

    static func search(snapshot: NotesDatabase.Snapshot, query: String?, folder: String?, limit: Int,
                       searchBody: Bool, readBody: (String) throws -> JSONObject) throws -> [JSONObject] {
        var results: [JSONObject] = []
        for note in snapshot.notes {
            if let folder, !folder.isEmpty, !note.folder.matches(folder) { continue }
            let titleMatches = query.map { $0.isEmpty || note.title.contains($0) } ?? true
            if !titleMatches && !searchBody { continue }
            let text: String
            var fallback: JSONObject?
            if let decoded = note.text { text = decoded }
            else {
                let body = try readBody(note.id)
                guard let plain = body.string("body"), body.string("folder") != nil, body.string("title") != nil else {
                    throw ToolError("Notes did not return a body and its folder metadata.")
                }
                text = plain
                fallback = body
            }
            if let query, !query.isEmpty {
                let currentTitle = fallback?.string("title") ?? note.title
                if !currentTitle.contains(query) && !(searchBody && text.contains(query)) { continue }
            }
            var metadata = note.metadata(text: text)
            if let fallback {
                // The app may have observed a move since the snapshot. Never
                // attach old folder metadata to fresh content before NoteGuard.
                for key in ["title", "folder", "modified", "folderPath", "account"] { metadata[key] = fallback[key] }
            }
            results.append(metadata)
            if results.count >= limit { break }
        }
        return results
    }

    private static func searchUsingApp(query: String?, folder: String?, limit: Int, searchBody: Bool) throws -> [JSONObject] {
        // PARENTHESES ARE LOad-BEARING. Written as
        // `folders whose name is "X" of acct`, AppleScript parses the `of acct`
        // as belonging to the STRING -- `name is ("X" of acct)` -- and fails
        // with -1723 "Can't get \"X\" of acct. Access not allowed.", which reads
        // like a permissions problem and is not one. The collection has to be
        // bound first: `(folders of acct) whose name is "X"`.
        let folderFilter = folder.map { "(folders of acct) whose name is \(quote($0))" }
            ?? "(folders of acct)"
        // Let Notes do the filtering when we can.
        let noteSelector = noteSelector(query: query, searchBody: searchBody)

        let source = """
        tell application "Notes"
            set out to ""
            set matched to 0
            repeat with acct in accounts
                repeat with f in (\(folderFilter))
                    repeat with n in (\(noteSelector))
                        if matched >= \(limit) then exit repeat
                        set t to name of n
                        set b to plaintext of n
                        set snip to b
                        if (count of snip) > 160 then set snip to (text 1 thru 160 of snip)
                        set out to out & (id of n) & \(quote(separator)) & t & \(quote(separator)) & (name of f) & \(quote(separator)) & (name of acct) & \(quote(separator)) & ((modification date of n) as string) & \(quote(separator)) & (count of b) & \(quote(separator)) & snip & \(quote(recordSeparator))
                        set matched to matched + 1
                    end repeat
                    if matched >= \(limit) then exit repeat
                end repeat
                if matched >= \(limit) then exit repeat
            end repeat
            return out
        end tell
        """
        return try split(run(source, retryOnTimeout: true)).compactMap { fields in
            guard fields.count >= 7 else { return nil }
            return [
                "id": fields[0],
                "title": fields[1],
                "folder": fields[2],
                "account": fields[3],
                "modified": fields[4],
                "characters": Int(fields[5]) ?? 0,
                "snippet": fields[6].replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            ]
        }
    }

    /// Which notes of folder `f` the search visits. Title and body matching both
    /// happen inside Notes (`whose`); a body search matches the title too, as
    /// the old in-script check (`title & " " & body contains`) did.
    static func noteSelector(query: String?, searchBody: Bool) -> String {
        guard let query, !query.isEmpty else { return "notes of f" }
        let q = quote(query)
        return searchBody
            ? "notes of f whose (name contains \(q)) or (plaintext contains \(q))"
            : "notes of f whose name contains \(q)"
    }

    /// Just the note ids in a folder — no titles, no bodies.
    ///
    /// NoteGuard refreshes on a 60s TTL; it needs only folder membership.
    /// Without a database, the fallback asks for ids in one app collection.
    static func noteIds(inFolder folder: String) throws -> [String] {
        if let snapshot = NotesDatabase.shared.available() {
            return snapshot.notes.filter { $0.folder.matches(folder) }.map(\.id)
        }
        try requireLeafPolicyForFallback(folder)
        let source = """
        tell application "Notes"
            set out to ""
            repeat with acct in accounts
                repeat with f in ((folders of acct) whose name is \(quote(folder)))
                    -- One Apple Event for every id in the folder, not one per note.
                    set ids to id of notes of f
                    repeat with i in ids
                        set out to out & (contents of i) & \(quote(recordSeparator))
                    end repeat
                end repeat
            end repeat
            return out
        end tell
        """
        return try run(source, retryOnTimeout: true).stringValue?
            .components(separatedBy: recordSeparator)
            .filter { !$0.isEmpty } ?? []
    }

    /// Full body of one note, as plain text or HTML.
    ///
    /// Every value is bound to a variable before use. AppleScript returns a
    /// REFERENCE rather than a value for a chained property access, so
    /// `name of container of n` fails to coerce (-1700) and
    /// `count of (plaintext of n)` returns 1 instead of the character count.
    /// Binding first is what makes both correct.
    static func body(id: String, html: Bool) throws -> JSONObject {
        if let snapshot = NotesDatabase.shared.available() {
            guard let note = snapshot.notes.first(where: { $0.id == id }) else {
                throw ToolError("Note not found. Use notes_query to get a current id.")
            }
            if !html, let text = note.text { return note.body(text: text) }
            return try bodyUsingApp(id: id, html: html)
        }
        return try bodyUsingApp(id: id, html: html)
    }

    private static func bodyUsingApp(id: String, html: Bool) throws -> JSONObject {
        let field = html ? "body" : "plaintext"
        let source = """
        tell application "Notes"
            set n to note id \(quote(id))
            set t to name of n
            set f to container of n
            set fname to name of f
            set m to (modification date of n) as string
            set b to \(field) of n
            return t & \(quote(separator)) & fname & \(quote(separator)) & m & \(quote(separator)) & b
        end tell
        """
        let raw = try run(source, retryOnTimeout: true).stringValue ?? ""
        let parts = raw.components(separatedBy: separator)
        guard parts.count >= 4 else {
            throw ToolError("Note not found for id: \(id). Use notes_query to get a valid id.")
        }
        return [
            "id": id,
            "title": parts[0],
            "folder": parts[1],
            "modified": parts[2],
            "format": html ? "html" : "plaintext",
            // The body itself may contain the separator; rejoin the remainder.
            "body": parts[3...].joined(separator: separator)
        ]
    }

    /// Cheapest possible Apple Event: launches Notes.app and returns.
    ///
    /// The warm-up used to call `folders()`, which asks for `count of notes` in
    /// every folder of every account — an O(folders x notes) round trip,
    /// which can take minutes even with Notes.app ALREADY RUNNING. The point of
    /// warming was only ever to pay the app-launch cost off the critical path,
    /// and launching does not require reading anything.
    static func ping() throws {
        // Deliberately no retry. A warm-up that spends 135s across three
        // timeouts has stopped being an optimisation; if the first attempt does
        // not land, the first real caller can pay for one instead.
        _ = try run("tell application \"Notes\" to get name", retryOnTimeout: false)
    }

    static func folders() throws -> [JSONObject] {
        if let snapshot = NotesDatabase.shared.available() { return snapshot.folderMetadata }
        let source = """
        tell application "Notes"
            set out to ""
            repeat with acct in accounts
                repeat with f in folders of acct
                    set out to out & (name of acct) & \(quote(separator)) & (name of f) & \(quote(separator)) & \(quote(recordSeparator))
                end repeat
            end repeat
            return out
        end tell
        """
        return try split(run(source, retryOnTimeout: true)).compactMap { fields in
            guard fields.count >= 2 else { return nil }
            return ["account": fields[0], "folder": fields[1], "noteCount": NSNull(),
                    "noteCountUnavailable": true]
        }
    }

    // MARK: - Writes

    /// Creates a note. `body` is HTML — Notes renders the first line as the
    /// note's title, so we prepend the title as an `<h1>` rather than relying on
    /// the `name` property alone (which Notes overwrites from the body).
    static func create(folder: String, account: String?, title: String, bodyHTML: String) throws -> JSONObject {
        let html = "<h1>\(title)</h1>" + bodyHTML
        let resolved = try NotesDatabase.shared.available()?.resolveFolder(folder, account: account)
        let target = resolved.map { "folder id \(quote($0.id))" }
            ?? (account.map { "folder \(quote(folder)) of account \(quote($0))" } ?? "folder \(quote(folder))")
        defer { NotesDatabase.shared.invalidate(afterWrite: true) }

        // Report the account the note actually landed in. With both an iCloud
        // and a local "On My Mac" account, a folder-name collision could silently file notes somewhere that never
        // syncs to iPhone -- and a note that quietly stops syncing is a failure
        // you would otherwise only notice weeks later.
        let source = """
        tell application "Notes"
            set theFolder to \(target)
            set newNote to make new note at theFolder with properties {body:\(quote(html))}
            \(resolved.map { "set acctName to \(quote($0.account.name))" } ?? "set acct to container of theFolder\nset acctName to name of acct")
            set noteId to id of newNote
            set noteName to name of newNote
            return noteId & \(quote(separator)) & noteName & \(quote(separator)) & acctName
        end tell
        """
        let fields = try split(run(source)).first ?? []
        guard fields.count >= 2 else {
            throw ToolError("Notes did not return the created note. Check that folder \"\(folder)\" exists.")
        }
        var created: JSONObject = ["id": fields[0], "title": fields[1], "folder": resolved?.name ?? folder]
        if let resolved { created["folderPath"] = resolved.path }
        if fields.count >= 3 {
            created["account"] = fields[2]
            created["syncsToOtherDevices"] = fields[2] == "iCloud"
        }
        return created
    }

    /// Appends HTML to an existing note, found by id or by exact title.
    static func append(noteId: String?, title: String?, folder: String?, account: String?, html: String) throws -> JSONObject {
        defer { NotesDatabase.shared.invalidate(afterWrite: true) }
        let snapshot = NotesDatabase.shared.available()
        let locator: String
        if let noteId, !noteId.isEmpty {
            locator = "set theNote to note id \(quote(noteId))"
        } else if let title, !title.isEmpty, let snapshot {
            let note = try appendTarget(snapshot: snapshot, title: title, folder: folder, account: account,
                blockedFolders: NoteGuard.blockedFolders, isProtected: { NoteGuard.isProtected(id: $0) })
            locator = "set theNote to note id \(quote(note.id))"
        } else if let title, !title.isEmpty {
            try NoteGuard.blockedFolders.forEach(requireLeafPolicyForFallback)
            if let folder, !folder.isEmpty {
                // Naming a read-blocked folder AND a title would let a caller
                // probe which titles exist in it -- a read capability wearing a
                // write tool's clothes. Appending into such a folder is still
                // possible by note id, which the writer already holds.
                if NoteGuard.isBlocked(folder: folder) {
                    throw ToolError(
                        "Appending by title is not available for \(folder) because it is "
                        + "read-blocked by policy: matching a title would reveal whether that "
                        + "title exists. Use `noteId` instead, or notes_create.")
                }
                let target = account.map { "folder \(quote(folder)) of account \(quote($0))" }
                    ?? "folder \(quote(folder))"
                locator = """
                set matches to (every note of \(target) whose name is \(quote(title)))
                    if (count of matches) is 0 then error "No matching note."
                    set theNote to item 1 of matches
                """
            } else {
                // Untargeted search. `whose ... and name of container is not "X"`
                // is NOT a usable filter -- Notes silently matches nothing rather
                // than erroring, which quietly broke every title-based append.
                // Iterate folders explicitly and skip the blocked ones instead.
                let skip = NoteGuard.blockedFolders
                    .map { "if fname is not \(quote($0)) then" }
                let close = String(repeating: "end if\n", count: skip.count)
                locator = """
                set theNote to missing value
                repeat with acct in accounts
                    repeat with f in folders of acct
                        set fname to name of f
                        \(skip.joined(separator: "\n"))
                        set matches to (every note of f whose name is \(quote(title)))
                        if (count of matches) > 0 then
                            set theNote to item 1 of matches
                        end if
                        \(close)
                        if theNote is not missing value then exit repeat
                    end repeat
                    if theNote is not missing value then exit repeat
                end repeat
                if theNote is missing value then error "No matching note."
                """
            }
        } else {
            throw ToolError("append requires either `noteId` or `title`.")
        }

        let source = """
        tell application "Notes"
            \(locator)
            set body of theNote to (body of theNote) & \(quote(html))
            set f to container of theNote
            return (id of theNote) & \(quote(separator)) & (name of theNote) & \(quote(separator)) & (name of f)
        end tell
        """
        let fields = try split(run(source)).first ?? []
        guard fields.count >= 2 else {
            throw ToolError("Could not find the note to append to.")
        }
        var result: JSONObject = ["id": fields[0], "title": fields[1], "appended": true]
        if fields.count >= 3 { result["folder"] = fields[2] }
        return result
    }

    static func appendTarget(snapshot: NotesDatabase.Snapshot, title: String, folder: String?, account: String?,
                             blockedFolders: [String], isProtected: (String) -> Bool) throws -> NotesDatabase.Note {
        let target = try folder.flatMap { $0.isEmpty ? nil : try snapshot.resolveFolder($0, account: account) }
        if let target, blockedFolders.contains(target.name) || blockedFolders.contains(target.path) {
            throw ToolError("Appending by title is unavailable in a read-blocked folder. Use noteId or notes_create.")
        }
        let matches = snapshot.notes.filter {
            $0.title == title && (target == nil || $0.folder.id == target?.id)
                && (account == nil || $0.folder.account.name == account)
                && !blockedFolders.contains($0.folder.name) && !blockedFolders.contains($0.folder.path)
                && !isProtected($0.id)
        }
        guard matches.count == 1, let note = matches.first else {
            throw ToolError("No unique readable note matches that title. Use noteId from notes_query.")
        }
        return note
    }

    /// A move is Notes' move command, never copy-then-delete.
    static func move(noteId: String, folder: String, account: String?) throws -> JSONObject {
        let snapshot = NotesDatabase.shared.available()
        guard snapshot != nil || !NoteGuard.isActive else {
            throw ToolError("Cannot safely move notes while read-blocked folder policy cannot be resolved.")
        }
        let destination = try snapshot?.resolveFolder(folder, account: account)
        let target = destination.map { "folder id \(quote($0.id))" }
            ?? (account.map { "folder \(quote(folder)) of account \(quote($0))" } ?? "folder \(quote(folder))")
        if let snapshot, !snapshot.notes.contains(where: { $0.id == noteId }) {
            throw ToolError("Note not found. Use notes_query to get a current id.")
        }
        // Remember source protection before changing its folder, including on a
        // timeout where the move may already have succeeded.
        let sourceFolder = snapshot?.notes.first(where: { $0.id == noteId })?.folder
        if NoteGuard.isProtected(id: noteId) || NoteGuard.isBlocked(folder: sourceFolder?.name)
            || NoteGuard.isBlocked(folder: sourceFolder?.path) || NoteGuard.isBlocked(folder: destination?.name ?? folder)
            || NoteGuard.isBlocked(folder: destination?.path) {
            NoteGuard.register(id: noteId)
        }
        defer { NotesDatabase.shared.invalidate(afterWrite: true) }
        _ = try run("tell application \"Notes\" to move note id \(quote(noteId)) to \(target)")
        var result: JSONObject = ["id": noteId, "folder": destination?.name ?? folder, "moved": true]
        if let destination { result["folderPath"] = destination.path }
        return result
    }

    /// Create or rename only. Notes does not safely script folder moves/deletes.
    static func folder(action: String, name: String, folder: String?, parent: String?, account: String?) throws -> JSONObject {
        guard action == "create" || action == "rename" else {
            throw ToolError("Folders may only be created or renamed; moving/deleting folders is not supported.")
        }
        let snapshot = NotesDatabase.shared.available()
        let source: String
        if action == "rename" {
            guard let folder else { throw ToolError("Renaming requires folder (id, name or path).") }
            let resolved = try snapshot?.resolveFolder(folder, account: account)
            // Renaming a blocked folder would remove its name-based guard for
            // later notes. Require the operator to change policy deliberately.
            try validateFolderRename(resolved: resolved, requested: folder, blockedFolders: NoteGuard.blockedFolders)
            let target = resolved.map { "folder id \(quote($0.id))" }
                ?? (account.map { "folder \(quote(folder)) of account \(quote($0))" } ?? "folder \(quote(folder))")
            source = "set f to \(target)\nset name of f to \(quote(name))\nreturn id of f"
        } else {
            let target: String
            if let parent {
                let resolved = try snapshot?.resolveFolder(parent, account: account)
                target = resolved.map { "folder id \(quote($0.id))" }
                    ?? (account.map { "folder \(quote(parent)) of account \(quote($0))" } ?? "folder \(quote(parent))")
            } else if let snapshot {
                target = "account id \(quote(try snapshot.resolveAccount(account).id))"
            } else if let account {
                target = "account \(quote(account))"
            } else {
                target = "default account"
            }
            source = "set f to make new folder at \(target) with properties {name:\(quote(name))}\nreturn id of f"
        }
        defer { NotesDatabase.shared.invalidate(afterWrite: true) }
        let id = try run("tell application \"Notes\"\n\(source)\nend tell").stringValue ?? ""
        guard !id.isEmpty else { throw ToolError("Notes did not return the folder id.") }
        return ["id": id, "folder": name, "action": action]
    }

    static func requireLeafPolicyForFallback(_ folder: String) throws {
        guard !folder.contains("/") && !folder.contains("\\") else {
            throw ToolError("Cannot resolve a read-blocked folder path without the Notes database.")
        }
    }

    static func validateFolderRename(resolved: NotesDatabase.Folder?, requested: String, blockedFolders: [String]) throws {
        guard !blockedFolders.isEmpty else { return }
        guard let resolved else { throw ToolError("Cannot safely rename folders while Notes policy cannot be resolved.") }
        guard !blockedFolders.contains(where: {
            $0 == requested || $0 == resolved.name || $0 == resolved.path || $0.hasPrefix(resolved.path + "/")
        }) else { throw ToolError("Renaming a read-blocked folder or its parent is not supported.") }
    }

}
