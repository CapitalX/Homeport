import Foundation

enum NotesOrganizeTools {
    static let all: [Tool] = [moveTool, folderTool]

    /// Keep the original Homeport spelling while rejecting ambiguous mixtures.
    static func moveArguments(_ args: JSONObject) throws -> (values: JSONObject, legacy: Bool) {
        guard args["noteId"] != nil || args["folder"] != nil else { return (args, false) }
        guard ["id", "ids", "to", "fromFolder", "moves", "expectedCount"].allSatisfy({ args[$0] == nil }) else {
            throw ToolError("Use noteId + folder or id/ids + to, not both.")
        }
        var values = args
        values["id"] = try requireString(args, "noteId", "note id")
        values["to"] = try requireString(args, "folder", "destination folder")
        values["noteId"] = nil; values["folder"] = nil
        return (values, true)
    }

    static func validateMoveEntry(_ entry: JSONObject) throws {
        let unknown = Set(entry.keys).subtracting(moveEntryKeys)
        guard unknown.isEmpty else { throw ToolError("Unknown move keys: \(unknown.sorted()).") }
        if let ids = entry["ids"] {
            guard let values = ids as? [String], !values.isEmpty, !values.contains(where: { $0.isEmpty }) else {
                throw ToolError("ids must be a nonempty array of note ids.")
            }
        }
        if entry["fromFolder"] != nil, entry.string("fromFolder") == nil {
            throw ToolError("fromFolder must be a string.")
        }
        if let raw = entry["expectedCount"] {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite, n.doubleValue >= 0, n.doubleValue < Double(Int.max),
                  n.doubleValue.rounded(.towardZero) == n.doubleValue else {
                throw ToolError("expectedCount must be a nonnegative integer.")
            }
        }
    }

    // MARK: notes_move

    /// Keys one `moves[]` entry accepts. Nested objects escape the top-level
    /// unknown-argument check, so they are validated here (see CLAUDE.md).
    static let moveEntryKeys: Set<String> = ["ids", "fromFolder", "expectedCount", "to"]

    /// One planned move, resolved before anything changes.
    struct PlannedMove {
        let ids: [String]
        let dest: NoteFolder
        let source: String   // "ids" or the from-folder path
    }

    private static let moveTool = Tool(
        name: "notes_move",
        description: """
        Move notes between folders, one or many. Moves only, never deletes. \
        Single: `id` + `to`. Bulk: `ids` + `to` (up to 200 per destination). Everything in a folder: \
        `fromFolder` + `to` -- call once without `expectedCount` to preview how many notes it holds, then \
        again with that `expectedCount` to move them (a changed count aborts, so a note synced in from \
        another device is never moved unseen). Several destinations in one call: `moves`, a list of \
        {ids | fromFolder + expectedCount, to}. Folders can be a path like "Projects/Ideas" or a unique name. \
        Read-blocked folders are off limits in both directions.
        """,
        inputSchema: Schema.object([
            "noteId": Schema.string("Alias for id; use with folder"),
            "folder": Schema.string("Alias for to; use with noteId"),
            "id": Schema.string("One note id (from notes_query)"),
            "ids": Schema.array("Note ids to move", items: ["type": "string"]),
            "fromFolder": Schema.string("Move every note directly in this folder (path or unique name)"),
            "expectedCount": Schema.integer("Required with fromFolder: the count its preview reported"),
            "to": Schema.string("Destination folder path or unique name, e.g. \"Projects/Planning\""),
            "moves": Schema.array("Several moves in one call: [{ids|fromFolder+expectedCount, to}]",
                                  items: ["type": "object"]),
            "account": Schema.string("Account for folder lookups (default: any)")
        ]),
        handler: { rawArgs in
            let (args, legacy) = try moveArguments(rawArgs)
            let account = args.string("account")
            let blocked = NoteGuard.blockedFolders
            var entries: [JSONObject] = []
            if args["moves"] != nil, args.array("moves") == nil { throw ToolError("moves must be an array.") }
            if let moves = args.array("moves") {
                if args["id"] != nil || args["ids"] != nil || args["fromFolder"] != nil || args["to"] != nil || args["expectedCount"] != nil {
                    throw ToolError("Use either `moves` or the single-move arguments, not both.")
                }
                for (i, raw) in moves.enumerated() {
                    guard let entry = raw as? JSONObject else { throw ToolError("moves[\(i)] is not an object.") }
                    let unknown = Set(entry.keys).subtracting(moveEntryKeys)
                    if !unknown.isEmpty {
                        throw ToolError("moves[\(i)] has unknown keys \(unknown.sorted()); accepted: \(moveEntryKeys.sorted()).")
                    }
                    try validateMoveEntry(entry)
                    entries.append(entry)
                }
            } else {
                guard args["id"] == nil || args["ids"] == nil else { throw ToolError("Use id or ids, not both.") }
                var e: JSONObject = [:]
                if let id = args.string("id") { e["ids"] = [id] }
                if let ids = args.array("ids") {
                    e["ids"] = ((e["ids"] as? [Any]) ?? []) + ids
                }
                for k in ["fromFolder", "expectedCount", "to"] { if let v = args[k] { e[k] = v } }
                try validateMoveEntry(e)
                entries.append(e)
            }
            guard !entries.isEmpty else { throw ToolError("Nothing to move.") }

            // Resolve EVERYTHING first, so a bad entry fails before any note moves.
            var plans: [PlannedMove] = []
            var previews: [JSONObject] = []
            for (i, e) in entries.enumerated() {
                let label = entries.count > 1 ? "moves[\(i)]: " : ""
                guard let to = e.string("to"), !to.isEmpty else { throw ToolError("\(label)`to` is required.") }
                let dest = try NoteFolders.resolve(to, account: account)
                if NotesOrganize.isOffLimits(dest, blocked: blocked) {
                    throw ToolError("\(label)\(dest.path) is off limits as a destination (read-blocked or Recently Deleted).")
                }
                let ids = e.stringArray("ids") ?? []
                if let from = e.string("fromFolder") {
                    guard ids.isEmpty else { throw ToolError("\(label)use `ids` or `fromFolder`, not both.") }
                    let src = try NoteFolders.resolve(from, account: account)
                    if NotesOrganize.isOffLimits(src, blocked: blocked) {
                        throw ToolError("\(label)\(src.path) is off limits as a source (read-blocked or Recently Deleted).")
                    }
                    if src.id == dest.id { throw ToolError("\(label)source and destination are the same folder.") }
                    let found = try NotesOrganize.noteIds(in: src)
                    guard let expected = e.int("expectedCount") else {
                        previews.append(["fromFolder": src.path, "to": dest.path, "noteCount": found.count])
                        continue
                    }
                    guard expected == found.count else {
                        throw ToolError("\(label)\(src.path) now holds \(found.count) notes, not \(expected). "
                            + "Nothing was moved. Preview again and pass the new count.")
                    }
                    if !found.isEmpty { plans.append(PlannedMove(ids: found, dest: dest, source: src.path)) }
                } else {
                    guard !ids.isEmpty else { throw ToolError("\(label)give `ids` (or `id`) or `fromFolder`.") }
                    plans.append(PlannedMove(ids: ids, dest: dest, source: "ids"))
                }
            }
            if !previews.isEmpty {
                return ["preview": true, "moves": previews,
                        "message": "Nothing moved yet. Call again with expectedCount set to each noteCount."]
            }
            let allIds = plans.flatMap(\.ids)
            if allIds.contains(where: { NoteGuard.isProtected(id: $0) }) {
                throw ToolError("One or more of these notes is in a read-blocked folder. Nothing was moved.")
            }

            let snapshot = NotesDatabase.shared.available()
            if let snapshot {
                // Validate every chunk before any write, preserving the all-plans preflight.
                _ = try NotesOrganize.moveTargets(ids: allIds, snapshot: snapshot, blocked: blocked)
            }
            var moved: [JSONObject] = []
            var failed: [JSONObject] = []
            var byDest: [JSONObject] = []
            for plan in plans {
                var count = 0
                for start in stride(from: 0, to: plan.ids.count, by: NotesOrganize.maxPerCall) {
                    let chunk = Array(plan.ids[start..<min(start + NotesOrganize.maxPerCall, plan.ids.count)])
                    let r: NotesOrganize.MoveResult
                    if let snapshot {
                        r = try NotesOrganize.moveNotes(ids: chunk, to: plan.dest, blocked: blocked,
                            snapshot: snapshot, write: { try NotesStore.run($0) })
                    } else {
                        r = try NotesOrganize.moveNotes(ids: chunk, to: plan.dest, blocked: blocked)
                    }
                    count += r.moved.count
                    moved += r.moved.map { var m = $0; m["to"] = plan.dest.path; return m }
                    failed += r.failed
                }
                byDest.append(["to": plan.dest.path, "from": plan.source, "moved": count])
            }
            var out: JSONObject = ["movedCount": moved.count, "moved": moved, "summary": byDest]
            if legacy, let row = moved.first {
                out["note"] = ["id": row["id"]!, "folder": plans[0].dest.name,
                               "folderPath": plans[0].dest.path, "moved": true]
            }
            if !failed.isEmpty { out["failed"] = failed }
            return out
        }
    )

    // MARK: notes_folder

    private static let folderTool = Tool(
        name: "notes_folder",
        description: """
        Shape the Notes folder tree. action=create: `path` like "Projects/Ideas" (missing parents are made \
        too; an existing folder is reused) or `paths` for several at once. action=rename: `folder` + new \
        `name`. action=move: `folder` + `parent` (a path, or "/" for the top level); it is recreated there and \
        its notes and subfolders move with it, and the old EMPTY folder is left behind (`oldFolderLeft`) to \
        remove by hand in Notes -- folders are never deleted by script. Read-blocked folders, Notes and \
        Recently Deleted cannot be renamed or moved.
        """,
        inputSchema: Schema.object([
            "action": Schema.string("create | rename | move", enumValues: ["create", "rename", "move"]),
            "path": Schema.string("For create: the folder path to make"),
            "paths": Schema.array("For create: several folder paths", items: ["type": "string"]),
            "folder": Schema.string("For rename/move: folder path or unique name"),
            "name": Schema.string("For rename: the new name (no `/`)"),
            "parent": Schema.string("For move: destination parent path, or \"/\" for top level"),
            "account": Schema.string("Account (default iCloud)")
        ], required: ["action"]),
        handler: { args in
            let blocked = NoteGuard.blockedFolders
            let account = args.string("account")
            let action = try requireString(args, "action", "create | rename | move")
            if action == "rename", args["parent"] != nil {
                throw ToolError("Use parent only for move, not rename.")
            }

            func editable(_ ref: String) throws -> NoteFolder {
                let f = try NoteFolders.resolve(ref, account: account)
                try NotesOrganize.validateFolderChange(f, in: NoteFolders.all(), blocked: blocked)
                return f
            }

            switch action {
            case "create":
                // Original Homeport calls use name + optional parent, not path.
                if args["name"] != nil {
                    guard args["path"] == nil, args["paths"] == nil else {
                        throw ToolError("Use name + parent or path/paths, not both.")
                    }
                    let name = try requireString(args, "name", "new folder name")
                    guard !name.contains("/") else { throw ToolError("A folder name cannot contain `/`.") }
                    return ["folder": try NotesStore.folder(action: action, name: name, folder: nil,
                                                            parent: args.string("parent"), account: account)]
                }
                if args["paths"] != nil, args["paths"] as? [String] == nil {
                    throw ToolError("paths must be an array of folder paths.")
                }
                var paths = args.stringArray("paths") ?? []
                if let p = args.string("path") { paths.insert(p, at: 0) }
                guard !paths.isEmpty else { throw ToolError("create needs `path` or `paths`.") }
                for path in paths { _ = try NoteFolders.components(path) }
                var made: [JSONObject] = []
                for p in paths {
                    let (f, n) = try NotesOrganize.ensure(path: p, account: account, blocked: blocked)
                    made.append(["path": f.path, "id": f.id, "account": f.account, "created": n > 0])
                }
                return ["folders": made]

            case "rename":
                let f = try editable(try requireString(args, "folder", "folder to rename"))
                let name = try requireString(args, "name", "new folder name")
                if name.contains("/") { throw ToolError("A folder name cannot contain `/`.") }
                if blocked.contains(name) || NotesOrganize.fixedFolders.contains(name) {
                    throw ToolError("\(name) is a reserved folder name.")
                }
                try NotesOrganize.rename(f, to: name)
                let parentPath = f.path.split(separator: "/").dropLast().joined(separator: "/")
                return ["renamed": true, "from": f.path, "path": parentPath.isEmpty ? name : parentPath + "/" + name,
                        "folder": ["id": f.id, "folder": name, "action": action]]

            case "move":
                let f = try editable(try requireString(args, "folder", "folder to move"))
                let parentRef = try requireString(args, "parent", "destination parent path, or \"/\"")
                var parent: NoteFolder?
                if parentRef.trimmingCharacters(in: .whitespaces) != "/" {
                    let p = try NoteFolders.resolve(parentRef, account: account ?? f.account)
                    if NotesOrganize.isOffLimits(p, blocked: blocked) {
                        throw ToolError("\(p.path) is off limits as a destination.")
                    }
                    parent = p
                }
                if f.parentId == parent?.id { return ["moved": false, "path": f.path, "message": "Already there."] }
                return try NotesOrganize.move(f, under: parent, blocked: blocked)

            default:
                throw ToolError("Unknown action \(action). Use create, rename or move.")
            }
        }
    )
}
