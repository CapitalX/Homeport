import Foundation

/// Authorization for the HTTP transport, keyed on Tailscale node identity.
///
/// There are deliberately **no bearer tokens and no secrets on disk**. The
/// caller is identified by `TailnetIdentity` from headers `tailscale serve`
/// overwrites and a client cannot forge, so authentication is already done by
/// WireGuard before a request reaches us. What remains is authorization: which
/// node may do what.
///
/// `policy.json` is therefore **not a credential file** — it is policy. Reading
/// it grants nobody anything, so it needs no password manager, no rotation, and
/// no special handling if it leaks. Revoking a device means removing it from the
/// tailnet or editing this file; there is no token to invalidate.
///
/// The stdio transport stays unauthenticated: reaching it already means being
/// able to run this binary as you.
enum Auth {

    enum Scope: String, CaseIterable {
        case read     // list/query only
        case write    // create/update, and deleting one item
        case message  // send an iMessage (outward-facing, so it stands alone)
        case run      // execute an allowlisted shortcut; never implied by write
        case screen   // see this Mac's screen, which can show anything; never implied by read
        case destroy  // delete or merge a whole calendar, list or contact; bulk deletes
        case admin    // the /admin settings page: edit policy.json itself. Never granted by a tool.

        /// Changes nothing: gets the read deadline, and needs no idempotencyKey.
        var isReadOnly: Bool { self == .read || self == .screen }
    }

    /// What `add-device.sh` grants when no scopes are given. Read-only: every
    /// write-capable scope is a deliberate choice at enrollment, because any
    /// client that reads other people's text (messages, invites, notes) can be
    /// steered by it.
    static let defaultScopes: Set<Scope> = [.read]

    struct Denial: Error {
        let status: Int
        let message: String
    }

    static let policyURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/homeport/policy.json")

    /// Which scope each tool requires. A static table rather than a field on
    /// `Tool`: the struct is built by memberwise init across 25 call sites with
    /// `handler` last, so adding a field would churn every tool file — and one
    /// table is one place to audit when asking "what can a read-only node do?"
    static let toolScopes: [String: Scope] = [
        "reminders_lists": .read,      "reminders_query": .read,
        "reminders_create": .write,    "reminders_bulk_create": .write,
        "reminders_update": .write,    "reminders_complete": .write,
        "reminders_delete": .write,    "reminders_bulk_delete": .destroy,
        "reminders_bulk_update": .write,

        "calendar_calendars": .read,   "calendar_query": .read,
        "calendar_freebusy": .read,
        "calendar_create_event": .write, "calendar_update_event": .write,
        "calendar_delete_event": .write,

        "contacts_query": .read,       "contacts_groups": .read,
        "contacts_duplicates": .read,  "contacts_merge": .destroy,
        "contacts_create": .write,     "contacts_update": .write,
        "contacts_delete": .destroy,   "contacts_me": .read,
        "contacts_vcard": .read,

        "notes_folders": .read,        "notes_query": .read,
        "notes_read": .read,           "notes_create": .write,
        "notes_append": .write,        "notes_update": .write,
        "notes_attachments": .read,

        "voicememos_list": .read,      "voicememos_transcript": .read,
        "voicememos_export": .write,

        "messages_query": .read,       "messages_chats": .read,
        "messages_picture": .read,     "messages_send": .message,

        // Running arbitrary code has its own scope and a handler allowlist.
        "shortcuts_list": .read,        "shortcuts_fetch": .read,
        "shortcuts_build": .write,      "shortcuts_run": .run,

        // Apple's servers, not this Mac's data; nothing is written anywhere.
        "maps_search": .read,          "maps_geocode": .read,
        "maps_directions": .read,

        // Read-only inside policy.json's filesRoots (FilesPolicy fails closed).
        "files_list": .read,           "files_search": .read,
        "files_recent": .read,         "files_read": .read,

        // A picture of whatever is open, so it has its own scope.
        "screen_capture": .screen,

        // Both are .read for themselves; what they RUN is checked per nested
        // call by `requiredScopes`, so a read-only node can batch reads and
        // nothing else, and starting a job costs the scope of the tool it runs.
        "bridge_ping": .read,          "bridge_batch": .read,
        "bridge_job": .read,
    ]

    /// Tools whose `action` argument decides what they do. Listing is a read,
    /// but deleting or merging a whole calendar or list is not, so the tool-level
    /// entry above can't be the whole answer. An action missing here needs
    /// `destroy`: the handlers reject unknown actions anyway, and this keeps a
    /// new one from being reachable by a read-only node.
    static let actionScopes: [String: [String: Scope]] = [
        "calendar_calendars": ["list": .read, "create": .write, "delete": .destroy],
        "reminders_lists": ["list": .read, "create": .write, "rename": .write,
                            "merge": .destroy, "delete": .destroy,
                            "create_group": .write, "rename_group": .write, "move_to_group": .write,
                            "create_section": .write, "rename_section": .write,
                            // Only an empty group can be deleted; a section's reminders stay. Still whole containers.
                            "delete_group": .destroy, "delete_section": .destroy],
        "notes_folders": ["list": .read, "create": .write, "rename": .write],
        // Deleting a group keeps its contacts, but it is still a whole container.
        "contacts_groups": ["list": .read, "create": .write, "rename": .write,
                            "addMember": .write, "removeMember": .write, "delete": .destroy],
    ]

    /// Unknown tool names require `write`, so a tool added later without a table
    /// entry fails closed rather than being reachable by a read-only node.
    static func requiredScope(forTool name: String, arguments: JSONObject = [:]) -> Scope {
        if let actions = actionScopes[name] {
            // Same default as the handlers: no action means list.
            return actions[arguments.string("action") ?? "list"] ?? .destroy
        }
        return toolScopes[name] ?? .write
    }

    /// Every scope one `tools/call` needs: the tool's own, plus one per call a
    /// `bridge_batch` or `bridge_job start` would make, recursively (a job may
    /// run a batch). The nested list is read leniently so a malformed entry is
    /// checked rather than skipped; it costs `write`, like any unknown tool.
    static func requiredScopes(forTool name: String, arguments: JSONObject) -> Set<Scope> {
        var needed: Set<Scope> = [requiredScope(forTool: name, arguments: arguments)]
        for call in BridgeTools.nestedCalls(tool: name, arguments: arguments) {
            needed.formUnion(requiredScopes(forTool: call.tool, arguments: call.arguments))
        }
        return needed
    }

    // MARK: - Policy

    struct Policy {
        let allowedUsers: Set<String>              // tailnet logins permitted at all
        let byAddress: [String: (node: String, scopes: Set<Scope>)]
        /// Notes folders that do not exist as far as a model is concerned: not
        /// listed, not searchable, not readable, not writable, never named in
        /// an error. Enforced by NoteGuard and the Notes store on every
        /// transport, not here, because this type only runs for HTTP.
        let hiddenNotes: HiddenNotes
        /// Handles `messages_send` may deliver to, normalized. Enforced in the
        /// tool handler rather than in `authorize`, for the same reason as
        /// `hiddenNotes`: this type only runs for HTTP, and stdio
        /// needs the rule just as much.
        ///
        /// Deliberately stores literal handles, never contact names —
        /// `contacts_update` can rewrite a stored phone number with no
        /// confirmation, so a name-keyed list would be trivially bypassable.
        let allowedRecipients: Set<String>
        /// Legacy names for migration hints only; never authorizes execution.
        let allowedShortcuts: Set<String>?
        /// How much of Messages a model may read. Enforced in the tool
        /// handlers (every transport), like the recipient allowlist.
        let messagesRead: MessagesRead
        /// Directories the `files_*` tools (and `voicememos_export`) may touch.
        /// Empty means none: the file tools fail closed.
        let filesRoots: [String]
        /// Where a future local model lives. Saved by the settings page and
        /// the `policy` subcommand, reported by `bridge_ping`; nothing routes
        /// to it yet.
        let localModel: LocalModel
    }

    /// `localModel` in policy.json: `{endpoint, headerName, headerValue}`. The
    /// bearer token is never here; it lives in the keychain (`Keychain`).
    struct LocalModel: Equatable {
        var endpoint = ""
        var headerName = ""
        var headerValue = ""

        static let none = LocalModel()
        var isConfigured: Bool { !endpoint.isEmpty }
        var json: JSONObject {
            var o: JSONObject = ["endpoint": endpoint]
            if !headerName.isEmpty { o["headerName"] = headerName; o["headerValue"] = headerValue }
            return o
        }
    }

    /// `hiddenNoteFolders` in policy.json: a list of names or paths, or an
    /// object `{folders, local}`. `local` is reserved for a future local model
    /// that may see these folders; it is parsed and reported, nothing acts on it.
    struct HiddenNotes: Equatable {
        let folders: [String]
        var local = false

        static let none = HiddenNotes(folders: [])
    }

    /// `messagesRead` in policy.json.
    ///
    /// - `heartbeat` (the default): a model learns THAT a message arrived,
    ///   when, from which handle (and which contact, when Contacts can say),
    ///   whether it carried an attachment, but never what it said. Handles in
    ///   `fullReadHandles` are the exception: their messages come back in full.
    /// - `full`: message text is returned.
    /// - `off`: every Messages read refuses.
    ///
    /// A picture counts as what a message said: `messages_picture` follows the same rule as its text.
    ///
    /// `local` is reserved for a future local model that may read in full
    /// regardless of mode; it is parsed and reported, nothing acts on it.
    ///
    /// Like `allowedRecipients`, the per-contact list holds literal handles,
    /// never names: a name can be re-pointed by editing a contact.
    struct MessagesRead: Equatable {
        enum Mode: String { case full, heartbeat, off }
        let mode: Mode
        let fullReadHandles: Set<String>
        var local = false

        static let full = MessagesRead(mode: .full, fullReadHandles: [])
        static let heartbeat = MessagesRead(mode: .heartbeat, fullReadHandles: [])

        func allowsText(from handle: String?) -> Bool {
            switch mode {
            case .full: return true
            case .off: return false
            case .heartbeat: return handle.map { fullReadHandles.contains(Auth.normalizeHandle($0)) } ?? false
            }
        }
    }

    /// Case-sensitive: Shortcuts can contain names differing only in case.
    static func normalizeShortcut(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Canonical form for comparing message handles.
    ///
    /// Phone numbers arrive punctuated in a dozen ways and email addresses are
    /// case-insensitive, so both sides of the comparison go through here. A
    /// leading `+` is preserved: it is the only part of a number's punctuation
    /// that carries meaning.
    static func normalizeHandle(_ handle: String) -> String {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.contains("@") else { return trimmed }
        let kept = trimmed.filter { $0.isNumber || $0 == "+" }
        return kept.isEmpty ? trimmed : kept
    }

    private static var cachedPolicy: Policy?
    private static var policyStamp: Date?
    private static var policyChecked = Date.distantPast
    private static let policyLock = NSLock()
    /// How often the file's modification time is looked at. A stat every two
    /// seconds is free; it is what lets `messages-access.sh` and
    /// `add-device.sh` take effect without a restart.
    static let policyRecheck: TimeInterval = 2

    static func policy() -> Policy {
        policyLock.lock(); defer { policyLock.unlock() }
        let now = Date()
        if let cachedPolicy {
            guard now.timeIntervalSince(policyChecked) >= policyRecheck else { return cachedPolicy }
            policyChecked = now
            let stamp = modificationDate(policyURL)
            guard stamp != policyStamp else { return cachedPolicy }
            Log.info("auth: policy file changed; reloading")
        }
        policyChecked = now
        policyStamp = modificationDate(policyURL)
        let loaded = loadPolicy()
        cachedPolicy = loaded
        return loaded
    }

    private static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func loadPolicy() -> Policy {
        // Fail CLOSED. A missing or malformed policy must not mean "allow
        // everything" -- an empty allowlist rejects every request instead.
        guard let data = try? Data(contentsOf: policyURL),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject else {
            Log.warn("auth: no readable policy; rejecting all HTTP requests")
            return Policy(allowedUsers: [], byAddress: [:], hiddenNotes: .none,
                          allowedRecipients: [], allowedShortcuts: nil, messagesRead: .heartbeat, filesRoots: [], localModel: .none)
        }
        return parsePolicy(root)
    }

    static func parsePolicy(_ root: JSONObject) -> Policy {
        let users = Set(root["allowedUsers"] as? [String] ?? [])
        var byAddress: [String: (node: String, scopes: Set<Scope>)] = [:]
        for (node, raw) in (root.object("nodes") ?? [:]) {
            guard let entry = raw as? JSONObject,
                  let address = entry.string("address") else { continue }
            let scopes = Set((entry["scopes"] as? [String] ?? []).compactMap(Scope.init(rawValue:)))
            byAddress[address] = (node, scopes)
        }
        let hidden = parseHiddenNotes(root)
        let recipients = Set((root["allowedRecipients"] as? [String] ?? []).map(normalizeHandle))
        let shortcuts = Set((root["allowedShortcuts"] as? [String] ?? [])
            .map(normalizeShortcut).filter { !$0.isEmpty })
        let messagesRead = parseMessagesRead(root.object("messagesRead"))
        // Roots are kept as written (a leading ~ allowed); FilesPolicy
        // resolves them against the real filesystem at call time.
        let roots = (root["filesRoots"] as? [String] ?? []).filter { !$0.isEmpty }
        Log.info("auth: policy loaded — \(users.count) user(s), \(byAddress.count) node(s)"
            + ", \(hidden.folders.count) hidden notes folder(s)"
            + ", \(recipients.count) allowed message recipient(s)"
            + ", messages read mode \(messagesRead.mode.rawValue)"
            + ", \(roots.count) files root(s)")
        let local = root.object("localModel") ?? [:]
        let localModel = LocalModel(endpoint: local.string("endpoint") ?? "",
                                    headerName: local.string("headerName") ?? "",
                                    headerValue: local.string("headerValue") ?? "")
        return Policy(allowedUsers: users, byAddress: byAddress, hiddenNotes: hidden,
                      allowedRecipients: recipients, allowedShortcuts: root["allowedShortcuts"] == nil ? nil : shortcuts,
                      messagesRead: messagesRead, filesRoots: roots,
                      localModel: localModel)
    }

    /// The settings page: an enrolled node holding `admin`, owned by an allowed
    /// user. There is no tool that reaches it, so a model has no route to
    /// policy.json however it is steered.
    static func authorizeAdmin(_ caller: TailnetIdentity.Caller, policy p: Policy = policy()) throws {
        if let login = caller.userLogin, !p.allowedUsers.contains(login) {
            throw Denial(status: 403, message: "Tailnet user '\(login)' is not permitted.")
        }
        guard let entry = p.byAddress[caller.address] else {
            throw Denial(status: 403, message: "Tailnet node \(caller.address) is not enrolled.")
        }
        guard entry.scopes.contains(.admin) else {
            throw Denial(status: 403, message: "Node '\(entry.node)' lacks the 'admin' scope. "
                         + "On the Mac: ./pipeline/add-device.sh \(entry.node) read,write,admin")
        }
    }

    /// `hiddenNoteFolders` as a list or as `{folders, local}`. The former key
    /// `readBlockedNoteFolders` (write-only folders) is folded in: those
    /// folders are now hidden, which is strictly more private.
    static func parseHiddenNotes(_ root: JSONObject) -> HiddenNotes {
        var folders: [String] = []
        var local = false
        if let list = root["hiddenNoteFolders"] as? [String] {
            folders = list
        } else if let object = root.object("hiddenNoteFolders") {
            folders = object["folders"] as? [String] ?? []
            local = object.bool("local") ?? false
        }
        if let legacy = root["readBlockedNoteFolders"] as? [String], !legacy.isEmpty {
            Log.warn("auth: readBlockedNoteFolders is now hiddenNoteFolders; those folders are hidden entirely")
            folders += legacy
        }
        var seen = Set<String>()
        return HiddenNotes(folders: folders.filter { !$0.isEmpty && seen.insert($0).inserted }, local: local)
    }

    /// Absent means heartbeat: a fresh install tells a model who wrote and
    /// when, never what, until the owner chooses otherwise. A mode that is
    /// present but not recognised fails closed to `off`: a typo must not
    /// quietly widen what a model can read.
    static func parseMessagesRead(_ raw: JSONObject?) -> MessagesRead {
        guard let raw else { return .heartbeat }
        let handles = Set((raw["fullReadHandles"] as? [String] ?? []).map(normalizeHandle))
        let local = raw.bool("local") ?? false
        let modeText = raw.string("mode") ?? "heartbeat"
        guard let mode = MessagesRead.Mode(rawValue: modeText.lowercased()) else {
            Log.warn("auth: messagesRead.mode is not full, heartbeat or off; reads are off until fixed")
            return MessagesRead(mode: .off, fullReadHandles: handles, local: local)
        }
        return MessagesRead(mode: mode, fullReadHandles: handles, local: local)
    }

    // MARK: - Checking

    /// The enrolled node name for a caller, for logging. nil when unenrolled.
    static func nodeName(for caller: TailnetIdentity.Caller) -> String? {
        policy().byAddress[caller.address]?.node
    }

    /// Authorize one JSON-RPC message for a resolved tailnet caller.
    static func authorize(_ msg: JSONObject, as caller: TailnetIdentity.Caller,
                          policy p: Policy = policy()) throws {

        // A user-owned device must belong to an allowed user. A tagged device
        // has no user (serve sends no identity headers for it), so for it the
        // enrollment-by-address check below is the whole gate -- and only a
        // tailnet admin can apply tags.
        if let login = caller.userLogin {
            guard p.allowedUsers.contains(login) else {
                throw Denial(status: 403, message:
                    "Tailnet user '\(login)' is not permitted. Add them to allowedUsers in policy.json.")
            }
        }

        // Unenrolled nodes get nothing. Being on the tailnet is necessary but not
        // sufficient -- a device must be named in policy before it can do
        // anything, so adding a node to the tailnet never silently grants access.
        guard let entry = p.byAddress[caller.address] else {
            throw Denial(status: 403, message:
                "Tailnet node \(caller.address) is not enrolled. Run "
                + "./pipeline/add-device.sh <name> to grant it scopes.")
        }
        let scopes = entry.scopes

        let method = msg.string("method") ?? ""
        // Handshake and discovery must work for any permitted caller, or a
        // read-only client cannot even connect.
        switch method {
        case "initialize", "ping", "tools/list",
             "resources/list", "resources/templates/list",
             "notifications/initialized", "notifications/cancelled", "initialized":
            return
        default: break
        }
        let params = msg.object("params") ?? [:]
        guard method == "tools/call" else {
            // `tasks/get`, `tasks/result`, `tasks/cancel` name one task, `subscriptions/listen` a list. Reading a
            // task gives its call's result, so it needs the scopes the call needed, now and not only back then.
            let ids = [params.string("taskId")].compactMap { $0 }
                + (params.object("notifications")?.stringArray("taskIds") ?? [])
            let missing = ids.reduce(into: Set<Scope>()) { $0.formUnion(TaskScopes.needed($1, caller: entry.node)) }
                .subtracting(scopes).map(\.rawValue).sorted()
            guard missing.isEmpty else {
                throw Denial(status: 403, message: "Node '\(entry.node)' lacks a scope this task's call needs: "
                             + missing.joined(separator: ", ") + ".")
            }
            return
        }

        let name = params.string("name") ?? ""
        let missing = requiredScopes(forTool: name, arguments: params.object("arguments") ?? [:])
            .subtracting(scopes).map(\.rawValue).sorted()
        guard missing.isEmpty else {
            let held = scopes.isEmpty ? "none" : scopes.map(\.rawValue).sorted().joined(separator: ", ")
            throw Denial(status: 403, message:
                "Node '\(entry.node)' lacks the '\(missing.joined(separator: ", "))' scope"
                + (missing.count == 1 ? "" : "s") + " required by \(name). "
                + "Held scopes: \(held). Edit nodes.\(entry.node) in policy.json to change this.")
        }
    }
}
