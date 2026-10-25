import Foundation

enum NotesTools {
    static let all: [Tool] = [foldersTool, queryTool, readTool, createTool, appendTool, moveTool, folderTool]

    // MARK: notes_folders

    private static let foldersTool = Tool(
        name: "notes_folders",
        description: "List Apple Notes folders across all accounts, with ids, nested folderPath values and note counts. If the database is unavailable, noteCount is null (never counted through the app). Use this to confirm a destination folder exists before notes_create.",
        inputSchema: Schema.object([:]),
        handler: { _ in
            ["folders": try NotesStore.folders()]
        }
    )

    // MARK: notes_query

    private static let queryTool = Tool(
        name: "notes_query",
        description: """
        Search notes by title and body, or list them. Returns METADATA AND A SNIPPET ONLY, never \
        full bodies — a Notes account can hold megabytes of HTML and returning it would swamp the \
        response for no benefit. Each result carries an `id`; pass that to notes_read for the full \
        text. Filter with `search` (case-sensitive substring across title and body), `folder`, and \
        `limit`. `characters` tells you how long the real body is before you fetch it.
        """,
        inputSchema: Schema.object([
            "search": Schema.string("Substring to match in title or body. Omit to list notes."),
            "folder": Schema.string("Restrict to a folder name, folderPath or id from notes_folders"),
            "limit": Schema.integer("Max results (default 25, max 200)"),
            "searchBody": Schema.boolean("Also match note bodies. Uses the database when available; unsupported bodies use Notes.app. Default false (title only).")
        ]),
        handler: { args in
            let limit = min(max(1, args.int("limit") ?? 25), 200)
            // A typo'd folder previously came back as a silent empty result,
            // indistinguishable from "that folder has no matching notes".
            if let folder = args.string("folder"), !folder.isEmpty {
                let known = try NotesStore.folders().flatMap { [$0.string("folder"), $0.string("folderPath"), $0.string("id")].compactMap { $0 } }
                if !known.contains(folder) {
                    let near = known.filter {
                        $0.lowercased().contains(folder.lowercased())
                            || folder.lowercased().contains($0.lowercased())
                    }
                    throw ToolError(
                        "No folder named \(folder)."
                        + (near.isEmpty
                            ? " Available folders: \(known.sorted().joined(separator: ", "))."
                            : " Did you mean: \(near.joined(separator: ", "))?"))
                }
            }

            let notes = try NotesStore.search(query: args.string("search"),
                                              folder: args.string("folder"),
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
                    "No note matched \($0) in note titles. Search is case-sensitive; set searchBody:true to search bodies too."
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
        description: "Create a note in Apple Notes. `folder` must already exist (see notes_folders). `body` is HTML — use <h2>, <ul>/<li>, <b>, <br>. Notes has no scriptable checklist type, so action items render as bullets; use reminders_create for anything that needs to be checked off.",
        inputSchema: Schema.object([
            "folder": Schema.string("Destination folder name, folderPath or id from notes_folders"),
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
            "folder": Schema.string("Folder name, folderPath or id to search when using `title`"),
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

    private static let moveTool = Tool(
        name: "notes_move",
        description: "Move one note by id into an existing folder. Uses Notes' move operation, never copy/delete. Folder moves and deletes are not supported.",
        inputSchema: Schema.object([
            "noteId": Schema.string("Note id from notes_query"),
            "folder": Schema.string("Destination folder name, folderPath or id from notes_folders"),
            "account": Schema.string("Destination account, to disambiguate folder names")
        ], required: ["noteId", "folder"]),
        handler: { args in
            ["note": try NotesStore.move(noteId: requireString(args, "noteId", "note id"),
                                         folder: requireString(args, "folder", "destination folder"),
                                         account: args.string("account"))]
        }
    )

    private static let folderTool = Tool(
        name: "notes_folder",
        description: "Create or rename a Notes folder. Never moves or deletes folders. Renaming a read-blocked folder is refused. Use notes_folders to list folders and ids.",
        inputSchema: Schema.object([
            "action": Schema.string("Operation", enumValues: ["create", "rename"]),
            "name": Schema.string("New folder name"),
            "folder": Schema.string("Folder id, name or folderPath to rename"),
            "parent": Schema.string("Existing parent folder id, name or folderPath for a new nested folder"),
            "account": Schema.string("Account name; required for a new root folder when multiple accounts exist")
        ], required: ["action", "name"]),
        handler: { args in
            let action = try requireString(args, "action", "folder operation")
            if (action == "create" && args["folder"] != nil) || (action == "rename" && args["parent"] != nil) {
                throw ToolError("Use folder only for rename, and parent only for create. Folder moves are not supported.")
            }
            return ["folder": try NotesStore.folder(action: action,
                name: requireString(args, "name", "new folder name"), folder: args.string("folder"),
                parent: args.string("parent"), account: args.string("account"))]
        }
    )

}
