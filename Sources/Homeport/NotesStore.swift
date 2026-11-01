import Foundation

/// Database reads, with in-process Apple Events for writes and fallback.
enum NotesStore {

    static func run(_ source: String, timeout: Int = 45) throws -> NSAppleEventDescriptor {
        try CallDeadline.check()
        return try BridgeQueue.notes.perform { try runOnce(source, timeout: timeout) }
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

    private static func runOnce(_ source: String, timeout: Int = 45) throws -> NSAppleEventDescriptor {
        if let last = lastCallEnded {
            let since = Date().timeIntervalSince(last)
            if since < minimumGap { Thread.sleep(forTimeInterval: minimumGap - since) }
        }
        defer { lastCallEnded = Date() }
        try CallDeadline.check()
        let bounded = """
        with timeout of \(timeout) seconds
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
    static let separator = "\u{001F}"
    static let recordSeparator = "\u{001E}"

    static func split(_ descriptor: NSAppleEventDescriptor) -> [[String]] {
        guard let raw = descriptor.stringValue, !raw.isEmpty else { return [] }
        return raw.components(separatedBy: recordSeparator)
            .filter { !$0.isEmpty }
            .map { $0.components(separatedBy: separator) }
    }

    // MARK: - Reads

    static func search(query: String?, folder: NoteFolder?, limit: Int, searchBody: Bool) throws -> [JSONObject] {
        if let snapshot = NotesDatabase.shared.available() {
            return try search(snapshot: snapshot, query: query, folder: folder?.id, limit: limit,
                              searchBody: searchBody, readBody: { try bodyUsingApp(id: $0, html: false) })
        }
        return try searchUsingApp(query: query, folder: folder, limit: limit, searchBody: searchBody)
    }

    static func search(snapshot: NotesDatabase.Snapshot, query: String?, folder: String?, limit: Int,
                       searchBody: Bool, readBody: (String) throws -> JSONObject) throws -> [JSONObject] {
        var results: [JSONObject] = []
        for note in snapshot.notes {
            if let folder, !folder.isEmpty, !note.folder.matches(folder) { continue }
            if NoteGuard.isHidden(folder: note.folder.path) { continue }
            let titleMatches = query.map { $0.isEmpty || note.title.localizedCaseInsensitiveContains($0) } ?? true
            if !titleMatches && !searchBody { continue }
            let text: String
            var fallback: JSONObject?
            if let decoded = note.text { text = decoded }
            // Title-only search never needs the full body: the stored snippet
            // stands in, so an undecodable body never costs a trip to Notes.
            else if !searchBody { text = note.snippet }
            else if let lossy = note.searchText { text = lossy }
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
                if !currentTitle.localizedCaseInsensitiveContains(query)
                    && !(searchBody && text.localizedCaseInsensitiveContains(query)) { continue }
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

    private static func searchUsingApp(query: String?, folder: NoteFolder?, limit: Int, searchBody: Bool) throws -> [JSONObject] {
        // PARENTHESES ARE LOad-BEARING. Written as
        // `folders whose name is "X" of acct`, AppleScript parses the `of acct`
        // as belonging to the STRING -- `name is ("X" of acct)` -- and fails
        // with -1723 "Can't get \"X\" of acct. Access not allowed.", which reads
        // like a permissions problem and is not one. The collection has to be
        // bound first: `(folders of acct) whose name is "X"`.
        // A named folder is targeted by id: `whose name is` only sees the top
        // level, and an id is unambiguous at any depth.
        let accountFilter = folder.map { "{account \(quote($0.account))}" } ?? "accounts"
        let folderFilter = folder.map { "{folder id \(quote($0.id))}" }
            ?? "(folders of acct)"
        // Let Notes do the filtering when we can.
        let noteSelector = noteSelector(query: query, searchBody: searchBody)

        let source = """
        tell application "Notes"
            set out to ""
            set matched to 0
            repeat with acct in \(accountFilter)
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
        return try split(run(source)).compactMap { fields in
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

    /// Full body of one note, as plain text or HTML.
    ///
    /// Every value is bound to a variable before use. AppleScript returns a
    /// REFERENCE rather than a value for a chained property access, so
    /// `name of container of n` fails to coerce (-1700) and
    /// `count of (plaintext of n)` returns 1 instead of the character count.
    /// Binding first is what makes both correct.
    static func body(id: String, html: Bool) throws -> JSONObject {
        try NoteGuard.requireVisible(noteId: id)
        if let snapshot = NotesDatabase.shared.available() {
            guard let note = snapshot.notes.first(where: { $0.id == id }) else {
                throw ToolError("Note not found. Use notes_query to get a current id.")
            }
            if !html, let text = note.text { return NoteLinks.annotate(note.body(text: text)) }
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
        let raw = try run(source).stringValue ?? ""
        let parts = raw.components(separatedBy: separator)
        guard parts.count >= 4 else {
            throw ToolError("Note not found for id: \(id). Use notes_query to get a valid id.")
        }
        return NoteLinks.annotate([
            "id": id,
            "title": parts[0],
            "folder": parts[1],
            "modified": parts[2],
            "format": html ? "html" : "plaintext",
            // The body itself may contain the separator; rejoin the remainder.
            "body": parts[3...].joined(separator: separator)
        ])
    }

    /// Cheapest possible Apple Event: launches Notes.app and returns.
    ///
    /// The warm-up used to call `folders()`, which asks for `count of notes` in
    /// every folder of every account — an O(folders x notes) round trip that
    /// can take minutes even with Notes.app ALREADY RUNNING. The point of
    /// warming was only ever to pay the app-launch cost off the critical path,
    /// and launching does not require reading anything.
    static func ping() throws {
        // Deliberately no retry. A warm-up that spends 135s across three
        // timeouts has stopped being an optimisation; if the first attempt does
        // not land, the first real caller can pay for one instead.
        _ = try run("tell application \"Notes\" to get name")
    }

    static func folders() throws -> [JSONObject] {
        try NoteFolders.enumerate().map(\.json)
    }

    // MARK: - Writes

    /// Creates a note. `body` is HTML — Notes renders the first line as the
    /// note's title, so we prepend the title as an `<h1>` rather than relying on
    /// the `name` property alone (which Notes overwrites from the body).
    static func create(folder: String, account: String?, title: String, bodyHTML: String) throws -> JSONObject {
        let html = "<h1>\(title)</h1>" + bodyHTML
        defer { invalidateAfterWrite() }
        // Resolved to an id so a nested folder (or a path) works, and a name
        // used at two depths is an error instead of a guess.
        let resolved = try NoteFolders.resolve(folder, account: account)
        let target = "folder id \(quote(resolved.id))"

        // Report the account the note actually landed in. With one account this
        // is always iCloud, but if a local "On My Mac" account is ever added, a
        // folder-name collision could silently file notes somewhere that never
        // syncs to iPhone -- and a note that quietly stops syncing is a failure
        // you would otherwise only notice weeks later.
        let source = """
        tell application "Notes"
            set theFolder to \(target)
            set newNote to make new note at theFolder with properties {body:\(quote(html))}
            set acctName to \(quote(resolved.account))
            set noteId to id of newNote
            set noteName to name of newNote
            return noteId & \(quote(separator)) & noteName & \(quote(separator)) & acctName
        end tell
        """
        let fields = try split(run(source)).first ?? []
        guard fields.count >= 2 else {
            throw ToolError("Notes did not return the created note. Check that folder \"\(folder)\" exists.")
        }
        var created: JSONObject = ["id": fields[0], "title": fields[1], "folder": resolved.name,
                                   "path": resolved.path, "folderPath": resolved.path]
        if fields.count >= 3 {
            created["account"] = fields[2]
            created["syncsToOtherDevices"] = fields[2] == "iCloud"
        }
        NotesDatabase.shared.invalidate(afterWrite: true)
        return NoteLinks.annotate(created, retries: 5)
    }

    /// Appends HTML to an existing note, found by id or by exact title.
    static func append(noteId: String?, title: String?, folder: String?, account: String?, html: String) throws -> JSONObject {
        defer { invalidateAfterWrite() }
        let snapshot = NotesDatabase.shared.available()
        let locator: String
        if let noteId, !noteId.isEmpty {
            try NoteGuard.requireVisible(noteId: noteId)
            locator = "set theNote to note id \(quote(noteId))"
        } else if let title, !title.isEmpty, let snapshot {
            let note = try appendTarget(snapshot: snapshot, title: title, folder: folder, account: account,
                                        hiddenFolders: NoteGuard.hiddenFolders, isHidden: { NoteGuard.isHidden(id: $0) })
            locator = "set theNote to note id \(quote(note.id))"
        } else if let title, !title.isEmpty {
            // Without the database a path policy cannot be checked against a
            // leaf name, so a title-based fallback is refused rather than guessed.
            try NoteGuard.hiddenFolders.forEach(requireLeafPolicyForFallback)
            if let folder, !folder.isEmpty {
                let resolved = try NoteFolders.resolve(folder, account: account)
                let target = "folder id \(quote(resolved.id))"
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
                let skip = NoteGuard.hiddenFolders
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
        return NoteLinks.annotate(result)
    }

    static func appendTarget(snapshot: NotesDatabase.Snapshot, title: String, folder: String?, account: String?,
                             hiddenFolders: [String], isHidden: (String) -> Bool) throws -> NotesDatabase.Note {
        let target = try folder.flatMap { $0.isEmpty ? nil : try snapshot.resolveFolder($0, account: account) }
        if let target, NoteGuard.matches(folder: target.path, blocked: hiddenFolders) || hiddenFolders.contains(target.id) {
            throw ToolError("No folder named \(folder ?? "").")
        }
        let matches = snapshot.notes.filter {
            $0.title == title && (target == nil || $0.folder.id == target?.id)
                && (account == nil || $0.folder.account.name == account)
                && !NoteGuard.matches(folder: $0.folder.path, blocked: hiddenFolders)
                && !isHidden($0.id)
        }
        guard matches.count == 1, let note = matches.first else {
            throw ToolError("No unique note matches that title. Use noteId from notes_query.")
        }
        return note
    }

    /// Replace a note's body, rename it, or move it to another folder, by id.
    /// Any combination; the receipt reports where the note ended up.
    static func update(noteId: String, title: String?, bodyHTML: String?, folder: String?, account: String?) throws -> JSONObject {
        try NoteGuard.requireVisible(noteId: noteId)
        defer { invalidateAfterWrite() }
        var statements: [String] = []
        if let bodyHTML {
            // Notes takes the first line as the title; keep the current one
            // unless a new one was given.
            if let title {
                statements.append("set body of theNote to \(quote("<h1>\(title)</h1>" + bodyHTML))")
            } else {
                statements.append("set body of theNote to \"<h1>\" & (name of theNote) & \"</h1>\" & \(quote(bodyHTML))")
            }
        } else if let title {
            statements.append("set name of theNote to \(quote(title))")
        }
        var destination: NoteFolder?
        if let folder, !folder.isEmpty {
            let resolved = try NoteFolders.resolve(folder, account: account)
            destination = resolved
            statements.append("move theNote to folder id \(quote(resolved.id))")
        }
        guard !statements.isEmpty else {
            throw ToolError("Nothing to change: pass `body`, `title` or `folder`.")
        }
        let source = """
        tell application "Notes"
            set theNote to note id \(quote(noteId))
            \(statements.joined(separator: "\n    "))
            set theNote to note id \(quote(noteId))
            set f to container of theNote
            return (id of theNote) & \(quote(separator)) & (name of theNote) & \(quote(separator)) & (name of f)
        end tell
        """
        let fields = try split(run(source)).first ?? []
        guard fields.count >= 2 else { throw ToolError("Could not find the note to update.") }
        var result: JSONObject = ["id": fields[0], "title": fields[1], "updated": true]
        if fields.count >= 3 { result["folder"] = fields[2] }
        if let destination {
            result["folderPath"] = destination.path
            result["moved"] = true
        }
        if bodyHTML != nil { result["bodyReplaced"] = true }
        return NoteLinks.annotate(result)
    }

    /// The attachments of one note: id, name and content identifier. Contents
    /// stay in Notes; this says what is there.
    static func attachments(noteId: String) throws -> JSONObject {
        try NoteGuard.requireVisible(noteId: noteId)
        let source = """
        tell application "Notes"
            set n to note id \(quote(noteId))
            set f to container of n
            set out to (id of n) & \(quote(separator)) & (name of n) & \(quote(separator)) & (name of f) & \(quote(recordSeparator))
            repeat with a in attachments of n
                try
                    set aname to name of a
                on error
                    set aname to ""
                end try
                try
                    set cid to content identifier of a
                on error
                    set cid to ""
                end try
                set out to out & (id of a) & \(quote(separator)) & aname & \(quote(separator)) & cid & \(quote(recordSeparator))
            end repeat
            return out
        end tell
        """
        let rows = try split(run(source))
        guard let head = rows.first, head.count >= 3 else { throw ToolError("Note not found for id: \(noteId).") }
        let files = rows.dropFirst().filter { $0.count >= 3 }.map { r -> JSONObject in
            var o: JSONObject = ["id": r[0]]
            if !r[1].isEmpty { o["name"] = r[1] }
            if !r[2].isEmpty { o["contentIdentifier"] = r[2] }
            return o
        }
        return ["id": head[0], "title": head[1], "folder": head[2], "count": files.count, "attachments": files]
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
            if let resolved, NoteGuard.isHidden(folder: resolved.path) || NoteGuard.hiddenFolders.contains(resolved.id) {
                throw ToolError("No folder named \(folder).")
            }
            if resolved == nil, NoteGuard.isHidden(folder: folder) { throw ToolError("No folder named \(folder).") }
            // Renaming a blocked folder would remove its name-based guard for
            // later notes. Require the operator to change policy deliberately.
            try validateFolderRename(resolved: resolved, requested: folder, hiddenFolders: NoteGuard.hiddenFolders)
            let target = resolved.map { "folder id \(quote($0.id))" }
                ?? (account.map { "folder \(quote(folder)) of account \(quote($0))" } ?? "folder \(quote(folder))")
            source = "set f to \(target)\nset name of f to \(quote(name))\nreturn id of f"
        } else {
            let target: String
            if let parent {
                let resolved = try snapshot?.resolveFolder(parent, account: account)
                if (resolved.map { NoteGuard.isHidden(folder: $0.path) || NoteGuard.hiddenFolders.contains($0.id) } ?? NoteGuard.isHidden(folder: parent)) {
                    throw ToolError("No folder named \(parent).")
                }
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
        defer { invalidateAfterWrite() }
        let id = try run("tell application \"Notes\"\n\(source)\nend tell").stringValue ?? ""
        guard !id.isEmpty else { throw ToolError("Notes did not return the folder id.") }
        return ["id": id, "folder": name, "action": action]
    }

    static func requireLeafPolicyForFallback(_ folder: String) throws {
        guard !folder.contains("/") && !folder.contains("\\") else {
            throw ToolError("Cannot resolve a folder path policy without the Notes database. Use noteId.")
        }
    }

    static func invalidateAfterWrite() {
        NotesDatabase.shared.invalidate(afterWrite: true)
        NoteFolders.invalidate()
    }
    /// Renaming an ancestor of a hidden path would change that path and lift
    /// the policy from it, so the ancestor is refused as well.
    static func validateFolderRename(resolved: NotesDatabase.Folder?, requested: String, hiddenFolders: [String]) throws {
        guard !hiddenFolders.isEmpty else { return }
        guard let resolved else { throw ToolError("Cannot safely rename folders while Notes policy cannot be resolved.") }
        guard !hiddenFolders.contains(where: {
            $0 == requested || $0 == resolved.name || $0 == resolved.path || $0.hasPrefix(resolved.path + "/")
        }) else { throw ToolError("This folder cannot be renamed by policy.") }
    }

}
