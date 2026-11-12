import CReminderKit
import EventKit
import Foundation

/// List groups, sections, tags and subtasks: read from `RemindersDatabase`,
/// written through ReminderKit (`CReminderKit`). EventKit stays the path for
/// everything it can do; this file only adds what it cannot.
enum ReminderStructure {
    /// Per-reminder fields `reminders_create`/`_update` accept on top of EventKit's.
    static let reminderFields: Set<String> = ["tags", "addTags", "section", "parentId"]

    static let listActions = ["create_group", "rename_group", "move_to_group", "delete_group",
                              "create_section", "rename_section", "delete_section"]

    private static var ek: EventKitStore { EventKitStore.reminders }

    /// The database view, or nil (with no error) when it cannot be read; reads degrade, writes do not.
    static func snapshot() -> RemindersDatabase.Snapshot? { try? RemindersDatabase.load() }

    static func ensureAvailable() throws {
        if let missing = HPRKProbe() {
            throw ToolError("Groups, sections, tags and subtasks are unavailable on this macOS (\(missing)).")
        }
    }

    private static func check(_ error: String?) throws {
        if let error { throw ToolError(error) }
    }

    // MARK: reading

    /// Adds `tags`, `section`/`sectionId`, `parentId` and `subtaskCount` to a mapped reminder row.
    static func decorate(_ row: JSONObject, _ snap: RemindersDatabase.Snapshot?) -> JSONObject {
        guard let snap, let id = row["id"] as? String, let info = snap.info(id) else { return row }
        var row = row
        if !info.tags.isEmpty { row["tags"] = info.tags }
        if let sectionId = info.sectionId, let section = snap.sections.first(where: { $0.id == sectionId }) {
            row["section"] = section.name
            row["sectionId"] = section.id
        }
        if let parent = info.parentId { row["parentId"] = parent }
        if info.subtaskCount > 0 { row["subtaskCount"] = info.subtaskCount }
        return row
    }

    // MARK: per-reminder writes

    /// Tag names as Reminders stores them: no leading `#`, no spaces.
    static func tagList(_ args: JSONObject, _ key: String) throws -> [String]? {
        guard let raw = args[key] else { return nil }
        guard let values = raw as? [Any], values.allSatisfy({ $0 is String }) else {
            throw ToolError("`\(key)` must be an array of tag names, e.g. [\"errands\"].")
        }
        let tags = (values as! [String]).map {
            $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "^#+", with: "", options: .regularExpression)
        }
        if let bad = tags.first(where: { $0.isEmpty || $0.contains(where: \.isWhitespace) }) {
            throw ToolError("Tag `\(bad)` is not valid: tags are single words with no spaces.")
        }
        var seen = Set<String>()
        return tags.filter { seen.insert($0.lowercased()).inserted }
    }

    /// Checks the structure arguments before anything is saved, so a bad tag
    /// does not leave a half-applied reminder behind.
    static func validate(_ args: JSONObject) throws {
        guard reminderFields.contains(where: { args[$0] != nil }) else { return }
        _ = try tagList(args, "tags")
        _ = try tagList(args, "addTags")
        for key in ["section", "parentId"] where args[key] != nil && args.string(key) == nil {
            throw ToolError("`\(key)` must be a string (an empty string clears it).")
        }
        try ensureAvailable()
    }

    /// Applies tags, section and parent after the EventKit save. Returns true when anything changed.
    @discardableResult
    static func apply(_ args: JSONObject, to reminder: EKReminder) throws -> Bool {
        guard reminderFields.contains(where: { args[$0] != nil }) else { return false }
        let id = reminder.calendarItemIdentifier
        if let tags = try tagList(args, "tags") { try check(HPRKSetTags(id, tags, true)) }
        if let tags = try tagList(args, "addTags"), !tags.isEmpty { try check(HPRKSetTags(id, tags, false)) }
        if let parent = args.string("parentId") {
            guard parent.caseInsensitiveCompare(id) != .orderedSame else {
                throw ToolError("A reminder cannot be its own subtask.")
            }
            try check(HPRKSetParent(id, parent.isEmpty ? nil : parent))
        }
        if let section = args.string("section") {
            let snap = try RemindersDatabase.load()
            let current = snap.info(id)?.sectionId
            if section.isEmpty {
                try check(HPRKSetSection(id, nil, current))
            } else {
                let listId = reminder.calendar?.calendarIdentifier ?? ""
                guard let target = try snap.resolveSection(section, inList: listId) else {
                    throw ToolError("No section `\(section)` in `\(reminder.calendar?.title ?? "this list")`. "
                        + "Create it with reminders_lists action:create_section.")
                }
                try check(HPRKSetSection(id, target.id, current))
            }
        }
        return true
    }

    // MARK: reminders_lists actions

    static func listAction(_ action: String, _ args: JSONObject) throws -> JSONObject {
        try ensureAvailable()
        let snap = try RemindersDatabase.load()
        func requireList() throws -> EKCalendar {
            guard let cal = ek.reminderList(id: args.string("listId"), name: args.string("list")) else {
                throw ToolError("List not found. Provide a valid `listId` or `list` name.")
            }
            return cal
        }
        func requireGroup() throws -> RemindersDatabase.Group {
            let value = try requireString(args, "group", "the group name or id")
            guard let group = try snap.resolveGroup(value) else { throw ToolError("No group named `\(value)`.") }
            return group
        }
        func requireSection(in cal: EKCalendar) throws -> RemindersDatabase.Section {
            let value = try requireString(args, "section", "the section name or id")
            guard let section = try snap.resolveSection(value, inList: cal.calendarIdentifier) else {
                throw ToolError("No section `\(value)` in `\(cal.title)`.")
            }
            return section
        }
        func listsIn(_ group: RemindersDatabase.Group) -> [String] {
            ek.reminderCalendars().filter { snap.group(forList: $0.calendarIdentifier)?.id == group.id }.map(\.title)
        }

        switch action {
        case "create_group":
            let name = try requireString(args, "name", "the group name")
            if try snap.resolveGroup(name) != nil { throw ToolError("A group named `\(name)` already exists.") }
            var id: NSString?
            try check(HPRKCreateGroup(name, &id))
            return ["createdGroup": ["id": (id as String?) ?? "", "name": name]]

        case "rename_group":
            let group = try requireGroup()
            let name = try requireString(args, "name", "the new group name")
            try check(HPRKRenameList(group.id, name))
            return ["renamedGroup": ["id": group.id, "from": group.name, "to": name]]

        case "move_to_group":
            let cal = try requireList()
            let value = args.string("group") ?? ""
            let group = value.isEmpty ? nil : try snap.resolveGroup(value)
            if !value.isEmpty && group == nil {
                throw ToolError("No group named `\(value)`. Create it with action:create_group.")
            }
            try check(HPRKSetListGroup(cal.calendarIdentifier, group?.id))
            let previous: Any = snap.group(forList: cal.calendarIdentifier)?.name ?? NSNull()
            let target: Any = group?.name ?? NSNull()
            return ["moved": ["list": cal.title, "listId": cal.calendarIdentifier, "group": target, "from": previous]]

        case "delete_group":
            let group = try requireGroup()
            let inside = listsIn(group)
            // Deleting a group in Reminders can take its lists with it; only an empty one goes.
            guard inside.isEmpty else {
                throw ToolError("`\(group.name)` still holds \(inside.count) list(s): \(inside.joined(separator: ", ")). "
                    + "Move them out first with action:move_to_group and no `group`.")
            }
            guard args.bool("confirmDelete") == true else {
                return ["deleted": false, "wouldDelete": ["id": group.id, "name": group.name],
                        "message": "The group is empty. Re-call with confirmDelete: true to delete it."]
            }
            try check(HPRKDeleteGroup(group.id))
            return ["deletedGroup": group.name]

        case "create_section":
            let cal = try requireList()
            let name = try requireString(args, "name", "the section name")
            let existing = snap.sections(inList: cal.calendarIdentifier)
            if existing.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                throw ToolError("`\(cal.title)` already has a section named `\(name)`.")
            }
            var id: NSString?
            try check(HPRKCreateSection(cal.calendarIdentifier, name, existing.map(\.id), &id))
            return ["createdSection": ["id": (id as String?) ?? "", "name": name, "list": cal.title]]

        case "rename_section":
            let cal = try requireList()
            let section = try requireSection(in: cal)
            let name = try requireString(args, "name", "the new section name")
            try check(HPRKRenameSection(section.id, name))
            return ["renamedSection": ["id": section.id, "from": section.name, "to": name, "list": cal.title]]

        case "delete_section":
            let cal = try requireList()
            let section = try requireSection(in: cal)
            let members = snap.reminders.values.filter { $0.sectionId == section.id }.count
            guard args.bool("confirmDelete") == true else {
                return ["deleted": false, "wouldDelete": ["id": section.id, "name": section.name, "list": cal.title],
                        "reminders": members,
                        "message": "Not deleted. Its \(members) reminder(s) stay in `\(cal.title)`, outside any "
                            + "section. Re-call with confirmDelete: true."]
            }
            try check(HPRKDeleteSection(section.id))
            return ["deletedSection": section.name, "list": cal.title, "remindersKept": members]

        default:
            throw ToolError("Unknown action `\(action)`.")
        }
    }
}
