import Foundation

enum NotesTools {
    static let all: [Tool] = [foldersTool, queryTool, readTool, createTool, appendTool, updateTool, attachmentsTool]

    // MARK: notes_folders

    private static let foldersTool = Tool(
        name: "notes_folders",
        description: """
        List, create or rename Apple Notes folders. action=list (default) returns every folder across \
        all accounts, including subfolders, with database note counts (null when unavailable); `path` \
        (e.g. "Projects/Ideas") is how to target a nested folder in the other notes tools. create \
        needs `name` and optionally `parent` (a folder name, path or id) and `account`; rename needs \
        `folder` (name, path or id) and the new `name`. Folders are never moved or deleted here: Notes \
        does not script that safely. Use list to confirm a destination exists before notes_create.
        """,
        inputSchema: Schema.object([
            "action": Schema.string("list | create | rename", enumValues: ["list", "create", "rename"]),
            "name": Schema.string("create: the new folder's name; rename: the new name"),
            "folder": Schema.string("rename: the folder to rename (name, path or id)"),
            "parent": Schema.string("create: put the new folder inside this one (name, path or id); top level when omitted"),
            "account": Schema.string("Account name, when a name is ambiguous across accounts")
        ]),
        handler: { args in
            switch args.string("action") ?? "list" {
            case "list":
                return ["folders": try NoteFolders.enumerate().map(\.json)]
            case "create":
                let name = try requireString(args, "name", "the new folder's name")
                return ["created": try NotesStore.folder(action: "create", name: name, folder: nil,
                                                         parent: args.string("parent"), account: args.string("account"))]
            case "rename":
                let name = try requireString(args, "name", "the new name")
                let folder = try requireString(args, "folder", "the folder to rename")
                return ["renamed": try NotesStore.folder(action: "rename", name: name, folder: folder,
                                                         parent: nil, account: args.string("account"))]
            default:
                throw ToolError("`action` must be list, create or rename.")
            }
        }
    )

    // MARK: notes_query

    private static let queryTool = Tool(
        name: "notes_query",
        description: """
        Search notes by title and body, or list them. Returns METADATA AND A SNIPPET ONLY, never \
        full bodies — a Notes account can hold megabytes of HTML and returning it would swamp the \
        response for no benefit. Each result carries an `id`; pass that to notes_read for the full \
        text. Filter with `search` (case-insensitive substring of the title; add `searchBody` for \
        bodies), `folder`, and `limit`. `characters` tells you how long the real body is before you \
        fetch it.
        """,
        inputSchema: Schema.object([
            "search": Schema.string("Substring to match in the title (and body with searchBody), case-insensitive. Omit to list notes."),
            "folder": Schema.string("Restrict to one folder: a unique name or a path like Projects/Ideas"),
            "limit": Schema.integer("Max results (default 25, max 200)"),
            "searchBody": Schema.boolean("Also match note bodies. Uses the database, with per-note app fallback for unsupported bodies. Default false (title only).")
        ]),
        handler: { args in
            let limit = min(max(1, args.int("limit") ?? 25), 200)
            // A typo'd folder previously came back as a silent empty result,
            // indistinguishable from "that folder has no matching notes".
            // Resolving also makes a nested folder (or a path) targetable.
            let folder = try args.string("folder").flatMap { $0.isEmpty ? nil : $0 }
                .map { try NoteFolders.resolve($0) }

            let notes = try NotesStore.search(query: args.string("search"),
                                              folder: folder,
                                              limit: limit,
                                              searchBody: args.bool("searchBody") ?? false)
            var out: JSONObject = ["count": notes.count, "notes": notes]
            // AppleScript stops at `limit`, so a full page means there may be
            // more. Say so rather than letting a caller assume it saw everything.
            if notes.count == limit {
                out["truncated"] = true
                out["message"] = "Stopped at the \(limit)-note limit; there may be more. "
                    + "Raise `limit` or narrow with `search`/`folder`."
            }
            if notes.isEmpty {
                out["message"] = args.string("search").map {
                    "No note title contains \($0). Set searchBody:true to search bodies too."
                } ?? "No notes found."
            }
            return out
        }
    )

    // MARK: notes_read

    private static let readTool = Tool(
        name: "notes_read",
        description: """
        Read one note's full body by `id` (get ids from notes_query). Returns plain text by \
        default; set `html` true for the original markup, which is much larger and only worth it \
        if you need formatting or embedded links.
        """,
        inputSchema: Schema.object([
            "id": Schema.string("Note id from notes_query"),
            "html": Schema.boolean("Return HTML instead of plain text (default false)")
        ], required: ["id"]),
        handler: { args in
            let id = try requireString(args, "id", "note id")
            return try NotesStore.body(id: id, html: args.bool("html") ?? false)
        }
    )

    // MARK: notes_create

    private static let createTool = Tool(
        name: "notes_create",
        description: "Create a note in Apple Notes. `folder` must already exist (see notes_folders; action:create makes one). `body` is HTML — use <h2>, <ul>/<li>, <b>, <br>. Notes has no scriptable checklist type, so action items render as bullets; use reminders_create for anything that needs to be checked off.",
        inputSchema: Schema.object([
            "folder": Schema.string("Destination folder: a unique name or a path like Projects/Ideas"),
            "title": Schema.string("Note title; becomes the first heading in the body"),
            "body": Schema.string("Note body as HTML"),
            "account": Schema.string("Account name (default: the folder is looked up across accounts)")
        ], required: ["folder", "title", "body"]),
        handler: { args in
            let folder = try requireString(args, "folder", "destination folder name")
            let title = try requireString(args, "title", "note title")
            let body = try requireString(args, "body", "note body as HTML")
            return ["created": try NotesStore.create(
                folder: folder,
                account: args.string("account"),
                title: title,
                bodyHTML: body)]
        }
    )

    // MARK: notes_append

    private static let appendTool = Tool(
        name: "notes_append",
        description: "Append HTML to an existing note, located by `noteId` (from notes_create) or by exact `title` plus optional `folder`.",
        inputSchema: Schema.object([
            "noteId": Schema.string("Note id returned by notes_create"),
            "title": Schema.string("Exact note title, if you do not have the id"),
            "folder": Schema.string("Folder to search when using `title`"),
            "account": Schema.string("Account name, when using `title` with `folder`"),
            "html": Schema.string("HTML fragment to append")
        ], required: ["html"]),
        handler: { args in
            let html = try requireString(args, "html", "HTML fragment to append")
            return ["note": try NotesStore.append(
                noteId: args.string("noteId"),
                title: args.string("title"),
                folder: args.string("folder"),
                account: args.string("account"),
                html: html)]
        }
    )

    // MARK: notes_update

    private static let updateTool = Tool(
        name: "notes_update",
        description: """
        Change an existing note by `noteId`: move it with `folder` (name, path or id), rename it \
        with `title`, or replace its whole body with `body` (HTML). Replacing the body discards the \
        current one, so `body` needs `confirmReplace: true`; to add to a note instead, use \
        notes_append, which keeps what is there. Any combination of the three in one call.
        """,
        inputSchema: Schema.object([
            "noteId": Schema.string("Note id from notes_query or notes_create"),
            "folder": Schema.string("Move the note into this folder (name, path or id)"),
            "account": Schema.string("Account name, when the folder name is ambiguous"),
            "title": Schema.string("New title (the note's first line)"),
            "body": Schema.string("Replacement body as HTML; needs confirmReplace"),
            "confirmReplace": Schema.boolean("Must be true to replace the body")
        ], required: ["noteId"]),
        handler: { args in
            let id = try requireString(args, "noteId", "note id")
            if args.string("body") != nil, args.bool("confirmReplace") != true {
                throw ToolError("`body` replaces the note's whole body. Pass confirmReplace: true if that is "
                                + "intended, or use notes_append to add to it.")
            }
            return ["note": try NotesStore.update(noteId: id, title: args.string("title"),
                                                  bodyHTML: args.string("body"),
                                                  folder: args.string("folder"), account: args.string("account"))]
        }
    )

    // MARK: notes_attachments

    private static let attachmentsTool = Tool(
        name: "notes_attachments",
        description: """
        List what is attached to one note (images, files, links, scans): each attachment's id, name \
        and content identifier. Contents stay in Notes; this tells you what is there so you can say \
        "the note has two photos and a PDF" without reading megabytes of HTML.
        """,
        inputSchema: Schema.object([
            "id": Schema.string("Note id from notes_query")
        ], required: ["id"]),
        handler: { args in
            try NotesStore.attachments(noteId: try requireString(args, "id", "note id"))
        }
    )
}
