import Contacts
import Foundation

/// The settings page at `/admin` and its two JSON calls.
///
/// It is reached over the same socket and `tailscale serve` as the MCP
/// endpoint, so identity comes from the same headers; on top of that the node
/// must hold the `admin` scope (`Auth.authorizeAdmin`). It is not a tool: no
/// MCP call, batch or job can reach it, so a steered model has no route to the
/// file that decides what it may read. Writes go through `PolicyFile`, the
/// same code the `policy` subcommand uses, and the bridge notices them within
/// two seconds. Every change is audited by shape (counts and mode), never by
/// content.
enum Admin {
    static func handles(_ path: String) -> Bool { path == "/admin" || path.hasPrefix("/admin/") }

    typealias Reply = (_ status: Int, _ body: Data, _ contentType: String) -> Void

    static func handle(_ req: HTTPRequest, caller: TailnetIdentity.Caller, reply: @escaping Reply) {
        func json(_ status: Int, _ object: JSONObject) { reply(status, JSON.line(object), "application/json") }
        do {
            try Auth.authorizeAdmin(caller)
        } catch let denial as Auth.Denial {
            Log.warn("admin: \(Auth.nodeName(for: caller) ?? caller.address) denied — \(denial.message)")
            return json(denial.status, ["error": denial.message])
        } catch {
            return json(403, ["error": "\(error)"])
        }
        let node = Auth.nodeName(for: caller) ?? caller.address
        let path = req.path.split(separator: "?").first.map(String.init) ?? req.path

        switch (req.method, path) {
        case ("GET", "/admin"), ("GET", "/admin/"):
            reply(200, Data(AdminPage.html.utf8), "text/html; charset=utf-8")
        case ("GET", "/admin/api/state"):
            // Framework reads take their lanes; the page waits, the socket does not block.
            BridgeQueue.background.async { json(200, state()) }
        case ("POST", "/admin/api/policy"):
            guard let body = (try? JSONSerialization.jsonObject(with: req.body)) as? JSONObject else {
                return json(400, ["error": "Body was not a JSON object."])
            }
            let started = Date()
            do {
                var file = try PolicyFile()
                let detail = try apply(body, to: &file)
                try file.write()
                AuditLog.record(tool: "admin_policy", caller: node, transport: "http", outcome: "ok",
                                ms: Int(Date().timeIntervalSince(started) * 1000), detail: detail)
                json(200, ["ok": true, "summary": summary(file.policy)])
            } catch let error as ToolError {
                AuditLog.record(tool: "admin_policy", caller: node, transport: "http", outcome: "error",
                                ms: Int(Date().timeIntervalSince(started) * 1000))
                json(400, ["error": error.message])
            } catch {
                json(500, ["error": "Could not write policy.json: \(error.localizedDescription)"])
            }
        case ("POST", "/admin/api/token"):
            guard let body = (try? JSONSerialization.jsonObject(with: req.body)) as? JSONObject else {
                return json(400, ["error": "Body was not a JSON object."])
            }
            let token = (body.string("token") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                if token.isEmpty { try Keychain.deleteToken() } else { try Keychain.setToken(token) }
                AuditLog.record(tool: "admin_token", caller: node, transport: "http", outcome: "ok", ms: 0,
                                detail: ["action": token.isEmpty ? "removed" : "stored"])
                json(200, ["ok": true, "tokenSet": Keychain.hasToken()])
            } catch let error as ToolError {
                json(500, ["error": error.message])
            } catch {
                json(500, ["error": error.localizedDescription])
            }
        default:
            json(404, ["error": "Not found."])
        }
    }

    // MARK: - What the page shows

    /// Policy plus the pickers' choices: every Notes folder (hidden ones
    /// included, so they can be unhidden), contacts with their groups and
    /// handles, and handles from recent conversations that are not contacts.
    static func state() -> JSONObject {
        let policy = Auth.policy()
        var out: JSONObject = [
            "policy": summary(policy),
            "tokenSet": Keychain.hasToken(),
            "timeZone": TimeZone.current.identifier
        ]
        // Folders: the snapshot answers at once; the app walk takes the lane.
        if let folders = try? BridgeQueue.notes.perform({ try NoteFolders.enumerate(includeHidden: true) }) {
            let hidden = policy.hiddenNotes.folders
            out["folders"] = folders.map { f -> JSONObject in
                ["id": f.id, "name": f.name, "path": f.path, "account": f.account,
                 "noteCount": f.noteCount as Any? ?? NSNull(),
                 "hidden": NoteGuard.matches(folder: f.path, blocked: hidden) || hidden.contains(f.id)]
            }
        } else {
            out["foldersUnavailable"] = true
        }
        var contacts: [JSONObject] = []
        var groups: [String] = []
        if CNContactStore.authorizationStatus(for: .contacts) == .authorized {
            BridgeQueue.contacts.sync {
                let store = ContactsStore.shared
                var membership: [String: [String]] = [:]
                if let all = try? store.store.groups(matching: nil) {
                    for g in all.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                        groups.append(g.name)
                        let members = (try? store.store.unifiedContacts(
                            matching: CNContact.predicateForContactsInGroup(withIdentifier: g.identifier),
                            keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])) ?? []
                        for m in members { membership[m.identifier, default: []].append(g.name) }
                    }
                }
                for c in (try? store.allContacts()) ?? [] {
                    let name = CNContactFormatter.string(from: c, style: .fullName) ?? ""
                    guard !name.isEmpty else { continue }
                    let inGroups = membership[c.identifier] ?? []
                    for p in c.phoneNumbers {
                        let raw = p.value.stringValue
                        guard !ContactMatching.isShortcode(raw) else { continue }
                        contacts.append(["name": name, "handle": ContactMatching.e164(raw) ?? Auth.normalizeHandle(raw), "groups": inGroups])
                    }
                    for e in c.emailAddresses {
                        contacts.append(["name": name, "handle": Auth.normalizeHandle(e.value as String), "groups": inGroups])
                    }
                }
            }
        } else {
            out["contactsUnavailable"] = true
        }
        out["contacts"] = contacts
        out["groups"] = groups
        // Handles that have written recently but are not in Contacts.
        let known = Set(contacts.compactMap { $0.string("handle") })
        var recent: [String] = []
        BridgeQueue.messages.sync {
            guard let chats = try? MessagesStore.chats(limit: 80, since: nil) else { return }
            for chat in chats where chat.participants.count == 1 {
                let handle = Auth.normalizeHandle(chat.participants[0])
                if !known.contains(handle), !recent.contains(handle) { recent.append(handle) }
            }
        }
        out["recent"] = recent
        return out
    }

    static func summary(_ p: Auth.Policy) -> JSONObject {
        [
            "hiddenNoteFolders": p.hiddenNotes.folders,
            "hiddenLocal": p.hiddenNotes.local,
            "messagesMode": p.messagesRead.mode.rawValue,
            "fullReadHandles": p.messagesRead.fullReadHandles.sorted(),
            "messagesLocal": p.messagesRead.local,
            "filesRoots": p.filesRoots,
            "localModel": p.localModel.json
        ]
    }

    // MARK: - What the page saves

    /// Validates and applies one Save. Returns the audit detail: shape only.
    static func apply(_ body: JSONObject, to file: inout PolicyFile) throws -> [String: Any] {
        var detail: [String: Any] = [:]
        if let folders = body.stringArray("hiddenNoteFolders") {
            file.setHiddenFolders(folders, local: body.bool("hiddenLocal"))
            detail["hiddenFolders"] = file.hiddenFolders.count
        } else if let local = body.bool("hiddenLocal") {
            file.setHiddenFolders(file.hiddenFolders, local: local)
        }
        var mode: Auth.MessagesRead.Mode?
        if let raw = body.string("messagesMode") {
            guard let parsed = Auth.MessagesRead.Mode(rawValue: raw.lowercased()) else {
                throw ToolError("messagesMode must be heartbeat, full or off.")
            }
            mode = parsed
            detail["messagesMode"] = parsed.rawValue
        }
        var handles: [String]?
        if let raw = body.stringArray("fullReadHandles") {
            handles = raw.map(Auth.normalizeHandle)
            if let bad = handles?.first(where: { !PolicyFile.looksLikeHandle($0) }) {
                throw ToolError("\(bad) does not look like a phone number or an email address.")
            }
            detail["fullReadHandles"] = handles?.count ?? 0
        }
        if mode != nil || handles != nil || body.bool("messagesLocal") != nil {
            file.setMessages(mode: mode, handles: handles, local: body.bool("messagesLocal"))
        }
        if let roots = body.stringArray("filesRoots") {
            file.setFilesRoots(roots)
            detail["filesRoots"] = file.filesRoots.count
        }
        if let local = body.object("localModel") {
            var model = Auth.LocalModel(endpoint: local.string("endpoint")?.trimmingCharacters(in: .whitespaces) ?? "",
                                        headerName: local.string("headerName")?.trimmingCharacters(in: .whitespaces) ?? "",
                                        headerValue: local.string("headerValue") ?? "")
            if !model.endpoint.isEmpty {
                guard let url = URL(string: model.endpoint), let scheme = url.scheme,
                      ["http", "https"].contains(scheme), url.host != nil else {
                    throw ToolError("The local model endpoint must be an http(s) URL.")
                }
            }
            if model.headerName.isEmpty { model.headerValue = "" }
            file.setLocalModel(model)
            detail["localModel"] = model.isConfigured ? "configured" : "cleared"
        }
        return detail
    }
}
