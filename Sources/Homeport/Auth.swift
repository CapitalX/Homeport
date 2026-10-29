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
        case run      // run a shortcut: arbitrary code, may act on the physical world
        case destroy  // delete or merge a whole calendar, list or contact; bulk deletes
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
        "reminders_route": .write,
        "reminders_schedule": .write,

        "calendar_calendars": .read,   "calendar_query": .read,
        "calendar_create_event": .write, "calendar_update_event": .write,
        "calendar_delete_event": .write,

        "contacts_query": .read,       "contacts_groups": .read,
        "contacts_duplicates": .read,  "contacts_merge": .destroy,
        "contacts_create": .write,     "contacts_update": .write,
        "contacts_delete": .destroy,

        "notes_folders": .read,        "notes_query": .read,
        "notes_read": .read,           "notes_create": .write,
        "notes_append": .write,        "notes_move": .write, "notes_folder": .write,

        "voicememos_list": .read,      "voicememos_transcript": .read,
        "voicememos_transcribe": .write, "voicememos_summarize": .write,

        "messages_needs_reply": .write,
        "messages_query": .read,       "messages_send": .message,

        // shortcuts_fetch is .read despite being able to write files: with
        // save:true it only ever writes into the bridge's own outbox, which is a
        // cache and not the user's data. Building is .write: signing produces a
        // distributable artifact. Running has its own scope: it is arbitrary code
        // the owner wrote, which can send messages or unlock doors, so `write`
        // must not imply it. The handler also checks `allowedShortcuts`.
        "shortcuts_list": .read,        "shortcuts_fetch": .read,
        "shortcuts_build": .write,      "shortcuts_run": .run,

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
        "notes_folder": ["create": .write, "rename": .write, "move": .write],
        "calendar_calendars": ["list": .read, "create": .write, "delete": .destroy],
        "reminders_lists": ["list": .read, "create": .write, "rename": .write,
                            "merge": .destroy, "delete": .destroy],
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
        /// Notes folders whose CONTENT must never be returned. Writes still
        /// allowed. Enforced by NoteGuard on every transport, not here, because
        /// this type only runs for HTTP.
        let readBlockedNoteFolders: [String]
        /// Handles `messages_send` may deliver to, normalized. Enforced in the
        /// tool handler rather than in `authorize`, for the same reason as
        /// `readBlockedNoteFolders`: this type only runs for HTTP, and stdio
        /// needs the rule just as much.
        ///
        /// Deliberately stores literal handles, never contact names —
        /// `contacts_update` can rewrite a stored phone number with no
        /// confirmation, so a name-keyed list would be trivially bypassable.
        let allowedRecipients: Set<String>
        /// Shortcut names (or identifiers) `shortcuts_run` may run, exactly as
        /// written. Enforced in the tool handler, like `allowedRecipients`, so
        /// stdio obeys it too. Edited by hand: a shortcut that sends a message
        /// would otherwise route around `allowedRecipients`, and one that unlocks
        /// a door has no undo, so only list shortcuts that are safe to run on a
        /// model's say-so.
        let allowedShortcuts: Set<String>
    }

    /// Canonical form for comparing shortcut names: surrounding whitespace only.
    /// Case is kept, because Shortcuts treats "Lights" and "lights" as two
    /// different shortcuts.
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
    private static let policyLock = NSLock()

    static func policy() -> Policy {
        policyLock.lock(); defer { policyLock.unlock() }
        if let cachedPolicy { return cachedPolicy }
        let loaded = loadPolicy()
        cachedPolicy = loaded
        return loaded
    }

    private static func loadPolicy() -> Policy {
        // Fail CLOSED. A missing or malformed policy must not mean "allow
        // everything" -- an empty allowlist rejects every request instead.
        guard let data = try? Data(contentsOf: policyURL),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject else {
            Log.warn("auth: no readable policy at \(policyURL.path); rejecting all HTTP requests")
            return Policy(allowedUsers: [], byAddress: [:], readBlockedNoteFolders: [],
                          allowedRecipients: [], allowedShortcuts: [])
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
        let blocked = root["readBlockedNoteFolders"] as? [String] ?? []
        let recipients = Set((root["allowedRecipients"] as? [String] ?? []).map(normalizeHandle))
        let shortcuts = Set((root["allowedShortcuts"] as? [String] ?? [])
            .map(normalizeShortcut).filter { !$0.isEmpty })
        Log.info("auth: policy loaded — \(users.count) user(s), \(byAddress.count) node(s)"
            + (blocked.isEmpty ? "" : ", read-blocked notes folders: \(blocked.joined(separator: ", "))")
            + ", \(recipients.count) allowed message recipient(s)"
            + ", \(shortcuts.count) allowed shortcut(s)")
        return Policy(allowedUsers: users, byAddress: byAddress, readBlockedNoteFolders: blocked,
                      allowedRecipients: recipients, allowedShortcuts: shortcuts)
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
        case "initialize", "ping", "tools/list", "prompts/list",
             "resources/list", "resources/templates/list",
             "notifications/initialized", "notifications/cancelled", "initialized":
            return
        default: break
        }
        guard method == "tools/call" else { return }

        let params = msg.object("params") ?? [:]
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
