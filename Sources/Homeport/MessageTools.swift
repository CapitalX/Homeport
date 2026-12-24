import Contacts
import Foundation
import UniformTypeIdentifiers

enum MessageTools {
    static let all: [Tool] = [queryTool, chatsTool, pictureTool, sendTool]

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    // MARK: - Read modes

    /// The policy gate every Messages read passes. `off` refuses outright;
    /// `heartbeat` and `full` return the policy for per-row decisions.
    static func readPolicy() throws -> Auth.MessagesRead {
        let policy = Auth.policy().messagesRead
        guard policy.mode != .off else {
            throw ToolError("Reading Messages is turned off by policy (messagesRead.mode is \"off\").",
                            hint: "On the Mac, ./pipeline/messages-access.sh mode heartbeat (who texted, never what) "
                                + "or mode full. No restart is needed.")
        }
        return policy
    }

    /// In heartbeat mode a search would reveal content by matching it, so it
    /// is only allowed when the query is pinned to a handle whose messages
    /// are readable in full anyway.
    static func validateSearch(_ search: String?, handle: String?, policy: Auth.MessagesRead) throws {
        guard let search, !search.isEmpty, policy.mode == .heartbeat else { return }
        guard let handle, policy.allowsText(from: handle) else {
            throw ToolError("`search` is not available in heartbeat mode: matching text would reveal it. "
                            + "Search is allowed only with a `handle` enrolled for full read.",
                            hint: "./pipeline/messages-access.sh allow <handle> enrolls one contact for full read.")
        }
    }

    /// One message row for the response, under the read policy. Pure, so the
    /// redaction rule is testable without a database.
    static func row(_ m: ChatMessage, idByGUID: [String: Int], policy: Auth.MessagesRead,
                    contact: String?, attachments: [MessagesStore.Attachment]?) -> JSONObject {
        var out: JSONObject = [
            "id": m.rowId,
            "date": isoFormatter.string(from: m.date),
            "direction": m.isFromMe ? "sent" : "received",
            "handle": m.handle ?? NSNull(),
            "chat": m.chatName ?? NSNull(),
            "service": m.service ?? NSNull()
        ]
        if let contact { out["contact"] = contact }
        if m.hasAttachments { out["hasAttachments"] = true }
        if m.participants.count > 1 {
            out["isGroup"] = true
            out["participants"] = m.participants
        }
        guard policy.allowsText(from: m.handle) else {
            // The heartbeat: that it happened, when, from whom. Never what.
            out["text"] = NSNull()
            out["redacted"] = true
            if m.reaction != nil { out["isReaction"] = true }
            return out
        }
        out["text"] = m.text
        if let reaction = m.reaction {
            out["reaction"] = reaction
            // Apple stores a rendered pseudo-body on tapback rows
            // (`Liked "the original"`), which duplicates the message
            // being reacted to. Drop it: `reaction` + `reactionTo`
            // carry the same information unambiguously.
            out["text"] = ""
            if let target = m.reactionTo {
                out["reactionToGuid"] = target
                if let id = idByGUID[target] { out["reactionTo"] = id }
            }
        }
        if let attachments, !attachments.isEmpty {
            out["attachments"] = attachments.map { a -> JSONObject in
                var o: JSONObject = ["bytes": a.bytes]
                if let name = a.name { o["name"] = name }
                if let mime = a.mimeType { o["mimeType"] = mime }
                if let path = a.path { o["path"] = path }
                return o
            }
        }
        return out
    }

    /// Handle -> contact name, when Contacts is already granted. Never prompts:
    /// a Messages read must not raise a Contacts dialog. Phone handles compare
    /// by their last ten digits, emails case-insensitively, as contacts_query does.
    static func contactNames(for handles: Set<String>) -> [String: String] {
        guard !handles.isEmpty, CNContactStore.authorizationStatus(for: .contacts) == .authorized,
              let contacts = try? ContactsStore.shared.allContacts() else { return [:] }
        var byKey: [String: String] = [:]
        for c in contacts {
            let name = CNContactFormatter.string(from: c, style: .fullName) ?? ""
            guard !name.isEmpty else { continue }
            for p in c.phoneNumbers {
                if let k = ContactMatching.normalizePhone(p.value.stringValue), byKey[k] == nil { byKey[k] = name }
            }
            for e in c.emailAddresses {
                let k = ContactMatching.normalizeEmail(e.value as String)
                if byKey[k] == nil { byKey[k] = name }
            }
        }
        var out: [String: String] = [:]
        for h in handles {
            let key = h.contains("@") ? ContactMatching.normalizeEmail(h) : (ContactMatching.normalizePhone(h) ?? h)
            if let name = byKey[key] { out[h] = name }
        }
        return out
    }

    private static func modeNote(_ policy: Auth.MessagesRead) -> String? {
        guard policy.mode == .heartbeat else { return nil }
        return "Heartbeat mode: message text is withheld by policy"
            + (policy.fullReadHandles.isEmpty ? "." : " except for \(policy.fullReadHandles.count) enrolled handle(s).")
            + " You can tell that someone wrote, when, and who; not what they said."
    }

    // MARK: - Read

    private static let queryTool = Tool(
        name: "messages_query",
        description: """
        Read iMessage/SMS history from this Mac, newest first. Read-only — it opens the Messages \
        database with a read-only connection and never writes to it. Filter by `handle` (phone \
        number or email, substring match), `chatId` (from messages_chats), `search` (substring of \
        the text; a few percent of rows keep their body only in an archived form SQL cannot see), \
        `since` (an instant) or `sinceDays`, and `limit`. Each row carries `contact` when the handle \
        matches someone in Contacts. Use this to check whether someone replied, or to quote earlier \
        context before sending.

        What comes back depends on the Mac's policy (`messagesRead` in policy.json): full text, or \
        HEARTBEAT mode where `text` is null and `redacted` true — you learn that a message arrived, \
        when, from which handle and contact, and whether it carried an attachment, but never what it \
        said, except for handles the owner enrolled for full read. `search` is refused in heartbeat \
        mode unless pinned to an enrolled handle.

        Group threads set `isGroup` and list `participants`, since the `chat` field is otherwise an \
        opaque id. `hasAttachments` marks a message carrying a photo, sticker or file — those often \
        have empty `text`; `includeAttachments` adds their names, types and paths under `attachments`, \
        and messages_picture shows you a photo by the message's `id`.

        Tapbacks come back as `reaction` ("liked", "loved", "laughed", "emphasized", "questioned", \
        "disliked", a literal emoji, or "removed-*" when withdrawn) with `reactionTo` giving the id \
        of the message reacted to when it is present in the same result, and `reactionToGuid` always. \
        A tapback has an empty `text` — treat it as an annotation on another message, not as a \
        message of its own.
        """,
        inputSchema: Schema.object([
            "handle": Schema.string("Phone number or email to filter on, e.g. +15551234567 (substring match)"),
            "chatId": Schema.string("Only this conversation: the `id` or `identifier` from messages_chats"),
            "search": Schema.string("Only messages whose text contains this (case-insensitive)"),
            "since": Schema.date("Only messages at or after this instant"),
            "sinceDays": Schema.integer("Only messages from the last N days"),
            "limit": Schema.integer("Max messages to return (default 50, max 500)"),
            "includeAttachments": Schema.boolean("List each message's attachments (name, type, path) — default false")
        ]),
        handler: { args in
            let policy = try readPolicy()
            var filter = MessagesStore.Filter()
            filter.handle = args.string("handle")
            filter.chat = args.string("chatId")
            filter.search = args.string("search")
            filter.sinceDays = args.int("sinceDays")
            if let raw = args.string("since") {
                guard let date = DateParse.date(raw) else {
                    throw ToolError("Could not parse `since`: \(raw). Use \(Schema.dateForms).")
                }
                filter.since = date
            }
            let limit = args.int("limit") ?? 50
            filter.limit = limit
            try validateSearch(filter.search, handle: filter.handle, policy: policy)

            let (messages, total, files) = try MessagesStore.query(
                filter, attachments: args.bool("includeAttachments") == true && policy.mode == .full)

            // Let a caller resolve `reactionTo` to a message in this same
            // result without a second round trip.
            let idByGUID = Dictionary(messages.map { ($0.guid, $0.rowId) },
                                      uniquingKeysWith: { a, _ in a })
            let names = contactNames(for: Set(messages.compactMap(\.handle)))

            var result: JSONObject = [
                "count": messages.count,
                "total": total,
                "totalMatched": total,
                "readMode": policy.mode.rawValue,
                "messages": messages.map { m in
                    row(m, idByGUID: idByGUID, policy: policy,
                        contact: m.handle.flatMap { names[$0] }, attachments: files[m.rowId])
                }
            ]
            if let note = modeNote(policy) { result["note"] = note }
            // The SQL caps at 500 regardless of a larger `limit`; saying so
            // stops a caller treating a truncated page as the whole history.
            if messages.count < total {
                result["truncated"] = true
                result["message"] = "Showing \(messages.count) of \(total) matching messages"
                    + (limit > 500 ? " (capped at 500 per call)" : "")
                    + ". Narrow with `handle`, `chatId`, `search` or `since`."
            }
            return result
        }
    )

    private static let chatsTool = Tool(
        name: "messages_chats",
        description: """
        List conversations, most recently active first: who it is with (`participants`, with \
        `contact` names when Contacts knows them), the service, when the last message arrived, who \
        sent it (`lastDirection`), its text (`lastText`; withheld in heartbeat mode like \
        messages_query), `unread` and `messageCount`. `awaitingReply: true` keeps only threads whose \
        last message was received, which answers "who have I not replied to". Pass a chat's `id` to \
        messages_query as `chatId` to read it.
        """,
        inputSchema: Schema.object([
            "limit": Schema.integer("Max conversations (default 25, max 500)"),
            "since": Schema.date("Only conversations with a message at or after this instant"),
            "awaitingReply": Schema.boolean("Only threads whose last message was received, not sent (default false)")
        ]),
        handler: { args in
            let policy = try readPolicy()
            var since: Date?
            if let raw = args.string("since") {
                guard let date = DateParse.date(raw) else {
                    throw ToolError("Could not parse `since`: \(raw). Use \(Schema.dateForms).")
                }
                since = date
            }
            var chats = try MessagesStore.chats(limit: args.int("limit") ?? 25, since: since)
            if args.bool("awaitingReply") == true { chats = chats.filter { !$0.lastFromMe } }
            let names = contactNames(for: Set(chats.flatMap(\.participants)))
            var out: JSONObject = [
                "count": chats.count,
                "readMode": policy.mode.rawValue,
                "chats": chats.map { c -> JSONObject in
                    var o: JSONObject = [
                        "id": c.rowId,
                        "identifier": c.identifier,
                        "participants": c.participants,
                        "unread": c.unread,
                        "messageCount": c.messageCount,
                        "lastDirection": c.lastFromMe ? "sent" : "received"
                    ]
                    if let name = c.displayName { o["name"] = name }
                    if c.participants.count > 1 { o["isGroup"] = true }
                    if let service = c.service { o["service"] = service }
                    if let last = c.lastDate { o["lastAt"] = isoFormatter.string(from: last) }
                    if let handle = c.lastHandle { o["lastHandle"] = handle }
                    if c.lastHasAttachments { o["lastHasAttachments"] = true }
                    let contacts = c.participants.compactMap { names[$0] }
                    if !contacts.isEmpty { o["contacts"] = contacts }
                    // The counterparty decides readability: for a sent message
                    // that is still the person the thread is with.
                    let counterparty = c.lastHandle ?? c.participants.first
                    if policy.allowsText(from: counterparty) {
                        o["lastText"] = c.lastText
                    } else {
                        o["lastText"] = NSNull()
                        o["redacted"] = true
                    }
                    return o
                }
            ]
            if let note = modeNote(policy) { out["note"] = note }
            if chats.isEmpty { out["message"] = "No conversations matched." }
            return out
        }
    )

    // MARK: - Pictures

    /// Picture `number` (from 1) of one message. A picture is what somebody said,
    /// so it follows the rule for text: withheld in heartbeat mode unless its
    /// handle is enrolled, decided before anything about the attachments is looked at.
    static func picture(_ db: OpaquePointer, messageId: Int, number: Int, policy: Auth.MessagesRead,
                        home: URL = FilesPolicy.home) throws -> ImageResult {
        guard let message = try MessagesStore.query(db, .init(rowId: messageId, limit: 1)).first else {
            throw ToolError("No message with id \(messageId).", hint: "Use the `id` of a messages_query row.")
        }
        guard policy.allowsText(from: message.handle) else {
            throw ToolError("Pictures in this conversation are withheld by policy, like its text.",
                            hint: "On the Mac, ./pipeline/messages-access.sh allow <handle> enrolls one contact for full read.")
        }
        let pictures = MessagesStore.attachments(db, messageId: messageId).filter(isPicture)
        guard number >= 1, number <= pictures.count else {
            throw ToolError(pictures.isEmpty ? "Message \(messageId) has no picture."
                                             : "Message \(messageId) has \(pictures.count) picture(s); there is no number \(number).")
        }
        let name = pictures[number - 1].name ?? "The picture"
        // The path comes from chat.db, not from the caller, but it still may only lead into Messages' own folder.
        guard let path = pictures[number - 1].path,
              FileManager.default.fileExists(atPath: FilesPolicy.expand(path, home: home).path) else {
            throw ToolError("\(name) is not on this Mac.",
                            hint: "Messages keeps older attachments in iCloud. Open the conversation in Messages on the Mac to download it.")
        }
        let url = FilesPolicy.expand(path, home: home).resolvingSymlinksInPath().standardizedFileURL
        let folder = MessagesStore.attachmentsFolder(home: home).resolvingSymlinksInPath()
        guard FilesPolicy.isInside(url, root: folder) else {
            throw ToolError("\(name) is stored outside Messages' attachments folder, so it was not opened.")
        }
        let bytes = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard bytes <= FilesTools.maxReadBytes else {
            throw ToolError("\(name) is \(bytes / (1024 * 1024)) MB; pictures over \(FilesTools.maxReadBytes / (1024 * 1024)) MB are not opened.")
        }
        guard let result = try Pictures.result(of: url, json: ["id": messageId, "picture": number,
                                                               "pictures": pictures.count, "name": name]) else {
            throw ToolError("\(name) could not be opened as a picture.")
        }
        return result
    }

    private static func isPicture(_ file: MessagesStore.Attachment) -> Bool {
        if let mime = file.mimeType { return mime.hasPrefix("image/") }
        let type = file.path.flatMap { UTType(filenameExtension: ($0 as NSString).pathExtension) }
        return type?.conforms(to: .image) ?? false
    }

    private static let pictureTool = Tool(
        name: "messages_picture",
        description: """
        Look at a photo, screenshot or sticker someone sent or received in Messages, as an image. \
        Pass the `id` of a messages_query row with `hasAttachments`; when it carries several, \
        `picture` picks one and the result says how many `pictures` there are. Scaled down to at most \
        \(ScreenTools.maxSide) pixels; an animation shows its first frame, and videos and other files are \
        not pictures. Follows the same policy as message text: withheld in heartbeat mode except for \
        handles the owner enrolled for full read. Call it directly: a batch or job returns only text.
        """,
        inputSchema: Schema.object([
            "id": Schema.integer("The message: `id` from messages_query"),
            "picture": Schema.integer("Which of its pictures, from 1 (default 1)")
        ], required: ["id"]),
        handler: { args in
            let policy = try readPolicy()
            guard let id = args.int("id") else { throw ToolError("`id` is required (a message `id` from messages_query).") }
            return try MessagesStore.withDatabase {
                try picture($0, messageId: id, number: args.int("picture") ?? 1, policy: policy)
            }
        }
    )

    // MARK: - Write

    private static let sendTool = Tool(
        name: "messages_send",
        description: """
        Send an iMessage. THIS IS IRREVERSIBLE AND VISIBLE TO ANOTHER PERSON — a sent message \
        cannot be unsent. `confirmSend` must be explicitly true; without it this returns an error \
        describing what would have been sent, so a message is never dispatched on an ambiguous \
        instruction. Prefer a full E.164 phone number (+15551234567) or an Apple ID email that \
        already has a conversation. Requires the Messages Automation grant.
        """,
        inputSchema: Schema.object([
            "to": Schema.string("Recipient: phone number in E.164 form (+15551234567) or Apple ID email"),
            "body": Schema.string("The message text to send"),
            "confirmSend": Schema.boolean("Must be true to actually send. Omit to preview instead.")
        ], required: ["to", "body"]),
        handler: { args in
            guard let to = args.string("to"), !to.isEmpty else {
                throw ToolError("`to` is required (phone number in E.164 form, or Apple ID email).")
            }
            guard let body = args.string("body"), !body.isEmpty else {
                throw ToolError("`body` is required and must not be empty.")
            }

            // The actual boundary on this tool.
            //
            // `confirmSend` below is UX, not security: it is a field in the same
            // JSON object the caller authored, so a model acting on injected
            // instructions can simply set it -- and the preview response even
            // says how. This check cannot be reached the same way, because the
            // allowlist lives in a file no tool can write.
            //
            // Enforced here rather than in `Auth.authorize` because that runs
            // for HTTP only, and stdio -- the transport a local client actually
            // uses -- has no scope layer at all. Same placement reasoning as
            // NoteGuard.
            //
            // Fails closed: an absent or empty list sends nothing.
            let allowed = Auth.policy().allowedRecipients
            guard allowed.contains(Auth.normalizeHandle(to)) else {
                throw ToolError(
                    "Recipient '\(to)' is not enrolled, so nothing was sent. "
                    + (allowed.isEmpty
                        ? "No allowedRecipients are configured."
                        : "\(allowed.count) recipient(s) are enrolled.")
                    + " Add the handle to \"allowedRecipients\" in "
                    + "~/Library/Application Support/homeport/policy.json. "
                    + "This list is edited by hand on purpose.")
            }

            // The default must never be the irreversible outward-facing action.
            let confirmed = (args["confirmSend"] as? Bool) ?? false
            guard confirmed else {
                return [
                    "sent": false,
                    "wouldSend": ["to": to, "body": body],
                    "message": "Not sent. Re-call with confirmSend: true to actually deliver this. "
                        + "Sending an iMessage is irreversible and visible to the recipient."
                ]
            }

            try MessagesStore.send(to: to, body: body)

            // A clean Apple Event means Messages ACCEPTED the request, not that
            // anything was delivered: sending to a number not registered with
            // iMessage raises no AppleScript error but lands in chat.db with
            // is_sent=0 and a non-zero error. Read the real outcome back rather
            // than reporting the dispatch as a success.
            let at = isoFormatter.string(from: Date())
            guard let outcome = MessagesStore.confirmDelivery(to: to, within: 6) else {
                return [
                    "dispatched": true, "delivered": "unknown", "to": to,
                    "characters": body.count, "at": at,
                    "message": "Messages accepted the request but no delivery record appeared within 6s. "
                        + "Check the conversation in Messages to confirm."
                ]
            }
            if outcome.isSent {
                return ["dispatched": true, "delivered": true, "to": to,
                        "characters": body.count, "at": at]
            }
            return [
                "dispatched": true, "delivered": false, "to": to, "at": at,
                "errorCode": outcome.error,
                "message": "Messages could not deliver this (error \(outcome.error)). The usual cause is "
                    + "a number or address not registered with iMessage. A failed conversation may now "
                    + "be showing in Messages."
            ]
        }
    )
}
