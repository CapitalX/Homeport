import Foundation

/// Where a long call reports how far it has got.
///
/// A bulk tool or a batch knows its index and its total; this hands that to
/// whoever is listening without plumbing a callback through every handler. The
/// server installs a sink per `tools/call`: a background job's sink updates the
/// job's `progress`, and a stdio call that carried a `progressToken` also gets
/// `notifications/progress` lines. Over HTTP there is nothing to push to, so a
/// direct call's reports go nowhere; the job path is how a remote caller sees
/// progress.
enum Progress {
    typealias Sink = (_ done: Int, _ total: Int?, _ message: String?) -> Void

    private static let contextKey = "dev.homeport.progress"

    private final class Box {
        let sink: Sink
        init(_ sink: @escaping Sink) { self.sink = sink }
    }

    static func with(_ sink: @escaping Sink, _ work: () -> Void) {
        let previous = Thread.current.threadDictionary[contextKey]
        Thread.current.threadDictionary[contextKey] = Box(sink)
        defer { Thread.current.threadDictionary[contextKey] = previous }
        work()
    }

    /// No-op outside a call, so handlers can report unconditionally.
    static func report(_ done: Int, of total: Int? = nil, _ message: String? = nil) {
        (Thread.current.threadDictionary[contextKey] as? Box)?.sink(done, total, message)
    }
}

/// `fields`: the keys a list tool should return per row. Shared by every list
/// tool instead of re-implemented per handler, and applied at the chokepoint
/// after the note guard, so a projection can never bypass it. `id` is always
/// kept: a filtered row the caller cannot act on afterwards is a trap.
enum Projection {
    /// The tools that advertise `fields`. Rows are the top-level arrays of
    /// objects in their result (`events`, `reminders`, `contacts`, ...).
    static let tools: Set<String> = [
        "calendar_query", "calendar_freebusy", "reminders_query", "contacts_query",
        "contacts_duplicates", "notes_query", "notes_folders", "messages_query", "messages_chats",
        "voicememos_list", "files_search", "files_list", "files_recent", "maps_search", "shortcuts_list",
        "appledocs_search", "appledocs_frameworks"
    ]

    static let schema: JSONObject = Schema.array(
        "Optional. Only return these keys on each row, e.g. [\"id\",\"title\",\"due\"]; `id` is always kept. "
        + "Use it to keep a long listing small.",
        items: Schema.string("field name"))

    static func apply(_ fields: [String]?, to value: Any) -> Any {
        guard let fields, !fields.isEmpty, var out = value as? JSONObject else { return value }
        let keep = Set(fields).union(["id"])
        for (key, raw) in out {
            guard let rows = raw as? [JSONObject] else { continue }
            out[key] = rows.map { $0.filter { keep.contains($0.key) } }
        }
        return out
    }
}
