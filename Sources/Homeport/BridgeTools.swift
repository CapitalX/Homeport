import Foundation

/// Tools that act on other tools: run several in one request, or one in the
/// background.
///
/// Only the schemas and the bookkeeping live here. `MCPServer` runs both tools
/// itself, because a nested call needs the caller's identity and every guard,
/// and the chokepoint is the one place that has them. A plain handler would
/// have neither, so each one here throws if it is ever reached directly.
enum BridgeTools {
    static let all: [Tool] = [batchTool, jobTool]

    /// The two tools that must not run inside each other.
    static let names: Set<String> = ["bridge_batch", "bridge_job"]

    static let maxBatchCalls = 25

    struct NestedCall {
        let tool: String
        let arguments: JSONObject
    }

    /// The calls a `bridge_batch` or `bridge_job start` request would run, read
    /// leniently: every entry counts, a malformed one as an empty tool name, so
    /// a scope check sees the same list the handler goes on to refuse. Fail
    /// closed: an empty name needs `write`, like any unknown tool.
    static func nestedCalls(tool: String, arguments: JSONObject) -> [NestedCall] {
        switch tool {
        case "bridge_batch":
            return (arguments.array("calls") ?? []).map { entry in
                let call = entry as? JSONObject ?? [:]
                return NestedCall(tool: call.string("tool") ?? "", arguments: call.object("arguments") ?? [:])
            }
        case "bridge_job" where arguments.string("action") == "start":
            return [NestedCall(tool: arguments.string("tool") ?? "", arguments: arguments.object("arguments") ?? [:])]
        default:
            return []
        }
    }

    /// Strict reading of a batch's `calls`, with the index in every complaint:
    /// "one of your 25 entries is wrong" is not actionable.
    static func validate(calls raw: [Any], known: Set<String>) throws -> [NestedCall] {
        try raw.enumerated().map { (index, entry) -> NestedCall in
            guard let call = entry as? JSONObject else {
                throw ToolError("calls[\(index)] must be an object: {tool, arguments}.")
            }
            let extra = call.keys.filter { $0 != "tool" && $0 != "arguments" }.sorted()
            guard extra.isEmpty else {
                throw ToolError("calls[\(index)]: unknown field(s) \(extra.joined(separator: ", ")). "
                                + "Each call takes only `tool` and `arguments`.")
            }
            guard let tool = call.string("tool"), !tool.isEmpty else {
                throw ToolError("calls[\(index)]: `tool` is required.")
            }
            guard known.contains(tool) else { throw ToolError("calls[\(index)]: unknown tool \(tool).") }
            guard !names.contains(tool) else { throw ToolError("calls[\(index)]: \(tool) cannot run inside a batch.") }
            if call["arguments"] != nil, call.object("arguments") == nil {
                throw ToolError("calls[\(index)]: `arguments` must be an object.")
            }
            return NestedCall(tool: tool, arguments: call.object("arguments") ?? [:])
        }
    }

    /// Who owns a job. The enrolled node name over HTTP, nil over stdio; the
    /// prefixes keep a node named "stdio" apart from it (as `Idempotency` does).
    static func owner(_ caller: String?) -> String {
        (caller.map { "http:\($0)" } ?? "stdio") + (ShortcutAccess.current?.partition ?? "")
    }

    // MARK: bridge_batch

    private static let batchTool = Tool(
        name: "bridge_batch",
        description: """
        Run several tool calls in ONE request, in order, and get every result back together: one \
        round trip over the tailnet instead of one per call, and related calls (create, then \
        append) run in order. Each entry is {tool, arguments} and runs exactly as a direct call \
        would -- same checks, same audit record, its own `idempotencyKey` if given -- so a batch is \
        never a way around anything. Results come back per entry as {index, tool, isError, result}, \
        in order, `result` being the text a direct call would have returned. By default every entry \
        runs even when an earlier one failed; set `stopOnError` true to stop at the first failure \
        (the rest are reported as skipped). Up to \(maxBatchCalls) calls; bridge_batch and bridge_job \
        cannot be nested. Over the tailnet the node needs the scope of every tool in the batch.
        """,
        inputSchema: Schema.object([
            "calls": Schema.array("The calls to run, in order", items: Schema.object([
                "tool": Schema.string("Tool name, e.g. reminders_query"),
                "arguments": Schema.freeObject("That tool's arguments, exactly as for a direct call")
            ], required: ["tool"])),
            "stopOnError": Schema.boolean("Stop at the first failing call (default false: run them all)")
        ], required: ["calls"]),
        handler: { _ in throw ToolError("bridge_batch is run by the server itself.") }
    )

    // MARK: bridge_job

    private static let jobTool = Tool(
        name: "bridge_job",
        description: """
        Run a tool in the background and collect the result later, for calls that take longer than \
        a client will wait, such as a bridge_batch. `action: start` \
        with `tool` and `arguments` queues the call and returns a `jobId` at once; the call then \
        runs on its domain lane with the same checks and audit record. Background work has a \
        20-minute deadline including queue time, shared with any batch children; start/status \
        requests keep their normal transport deadlines. Poll with `action: status`, which reports \
        `progress` {done, total} for bulk tools and batches; pass `waitSeconds` (up to \
        \(JobStore.maxWaitSeconds)) to have status or result wait for completion instead of polling. \
        Read the outcome with `action: result` (the tool's result or error text, exactly as a direct \
        call would have returned it); see your jobs with `action: list`; stop one with `action: cancel`: \
        a queued job never runs, and a running bulk tool or batch stops at its next item (an Apple \
        Event already in flight finishes). A direct read that outlives its deadline is promoted to a \
        job automatically; the timeout reply names the jobId. Jobs belong to the caller that started \
        them and finished ones are kept for an hour, on disk when the bridge runs as a service, so a \
        restart does not lose a result. Over the tailnet, starting a job needs the scope of the tool it runs.
        """,
        inputSchema: Schema.object([
            "action": Schema.string("What to do", enumValues: ["start", "status", "result", "list", "cancel"]),
            "tool": Schema.string("start: the tool to run (any tool except bridge_job)"),
            "arguments": Schema.freeObject("start: that tool's arguments, exactly as for a direct call"),
            "jobId": Schema.string("status, result, cancel: the id that start returned"),
            "waitSeconds": Schema.integer("status, result: wait up to this many seconds for the job to finish before answering (max \(JobStore.maxWaitSeconds))")
        ], required: ["action"]),
        handler: { _ in throw ToolError("bridge_job is run by the server itself.") }
    )
}

/// What each MCP task's call needed, so a node that has lost a scope since can't
/// read or cancel the task either (`Auth.authorize`). The SDK checks the owner.
enum TaskScopes {
    private static let lock = NSLock()
    private static var tasks: [String: (caller: String?, scopes: Set<Auth.Scope>, expires: Date)] = [:]

    static func record(_ taskID: String, caller: String?, scopes: Set<Auth.Scope>) {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        tasks = tasks.filter { $0.value.expires > now }
        // No task outlives the retention, so an entry is never gone before its task.
        tasks[taskID] = (caller, scopes, now.addingTimeInterval(JobStore.retention))
    }

    /// Empty for a task `caller` did not make: the SDK answers that as unknown.
    static func needed(_ taskID: String, caller: String) -> Set<Auth.Scope> {
        lock.lock(); defer { lock.unlock() }
        guard let task = tasks[taskID], task.caller == caller else { return [] }
        return task.scopes
    }
}

/// The jobs `bridge_job` has started: bounded, per owner.
///
/// Queued and running jobs live in memory: a durable record of a write that may
/// or may not have landed before a crash is its own lie. FINISHED jobs are also
/// written to disk when a directory is given (the HTTP service), because the
/// watchdog restarts the process on purpose and a 15-minute batch's answer
/// should survive that. Their text was filtered by `NoteGuard` when produced.
final class JobStore {
    static let shared = JobStore(directory: JobStore.defaultDirectory)

    /// Only the long-lived service persists; a stdio server lives exactly as
    /// long as one client's session, and tests run with no transport set.
    static var defaultDirectory: URL? {
        guard DiagnosticTools.transportName(ProcessInfo.processInfo.environment) != "stdio" else { return nil }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/homeport/jobs", isDirectory: true)
    }

    enum State: String {
        case queued, running, done, failed, cancelled
        var isFinished: Bool { self == .done || self == .failed || self == .cancelled }
    }

    struct Job {
        let id: String
        let tool: String
        let owner: String
        let created: Date
        var state: State = .queued
        var started: Date?
        var finished: Date?
        var text: String?
        var isError = false
        var progressDone: Int?
        var progressTotal: Int?
        var cancelRequested = false
        /// Set when a direct call outlived its deadline and became this job.
        var promoted = false
        /// Runs an MCP task, which keeps its own copy of the result.
        var forTask = false

        func json(withResult: Bool, now: Date = Date()) -> JSONObject {
            var out: JSONObject = [
                "jobId": id, "tool": tool, "state": state.rawValue,
                "createdAt": JobStore.stamp.string(from: created)
            ]
            if let started { out["startedAt"] = JobStore.stamp.string(from: started) }
            if let finished {
                out["finishedAt"] = JobStore.stamp.string(from: finished)
                out["ms"] = Int(finished.timeIntervalSince(started ?? created) * 1000)
            } else if let started {
                out["runningSeconds"] = Int(now.timeIntervalSince(started))
            }
            if let progressDone {
                var p: JSONObject = ["done": progressDone]
                if let progressTotal { p["total"] = progressTotal }
                out["progress"] = p
            }
            if cancelRequested, !state.isFinished { out["cancelRequested"] = true }
            if promoted { out["promoted"] = true }
            if withResult, let text {
                out["isError"] = isError
                out["result"] = text
            }
            return out
        }

        fileprivate var record: JSONObject {
            var out = json(withResult: true)
            out["owner"] = owner
            return out
        }

        fileprivate init?(record r: JSONObject) {
            guard let id = r.string("jobId"), let tool = r.string("tool"), let owner = r.string("owner"),
                  let state = r.string("state").flatMap(State.init(rawValue:)), state.isFinished,
                  let created = r.string("createdAt").flatMap(JobStore.stamp.date(from:)) else { return nil }
            self.id = id; self.tool = tool; self.owner = owner; self.created = created
            self.state = state
            started = r.string("startedAt").flatMap(JobStore.stamp.date(from:))
            finished = r.string("finishedAt").flatMap(JobStore.stamp.date(from:))
            text = r.string("result")
            isError = r.bool("isError") ?? false
            promoted = r.bool("promoted") ?? false
        }

        init(id: String, tool: String, owner: String, created: Date) {
            self.id = id; self.tool = tool; self.owner = owner; self.created = created
        }
    }

    /// How long a finished job stays readable.
    static let retention: TimeInterval = 3600
    /// Across every owner, finished ones included.
    static let maxJobs = 200
    /// Queued or running, per owner: a client stuck in a start loop cannot
    /// fill the queue for everyone else.
    static let maxPendingPerOwner = 20
    /// The longest a status/result call may wait, inside the read budget.
    static let maxWaitSeconds = 12

    static let stamp = ISO8601DateFormatter()

    private let lock = NSCondition()
    private var jobs: [String: Job] = [:]
    private let directory: URL?
    private var warnedWrite = false

    init(directory: URL? = nil) {
        self.directory = directory
        load()
    }

    private func newJob(tool: String, owner: String) throws -> Job {
        prune()
        let pending = jobs.values.filter { !$0.state.isFinished }
        guard pending.filter({ $0.owner == owner }).count < Self.maxPendingPerOwner else {
            throw ToolError("You already have \(Self.maxPendingPerOwner) jobs queued or running. "
                            + "Wait for some to finish (action: list) before starting more.")
        }
        // Tasks are made for the client, not asked for: their finished jobs give way to new ones.
        if jobs.count >= Self.maxJobs,
           let oldest = jobs.values.filter({ $0.forTask && $0.state.isFinished }).min(by: { $0.created < $1.created }) {
            remove(oldest.id)
        }
        guard jobs.count < Self.maxJobs else {
            throw ToolError("The job table is full (\(Self.maxJobs)). Finished jobs expire after an hour.")
        }
        return Job(id: String(UUID().uuidString.prefix(12)).lowercased(), tool: tool, owner: owner, created: Date())
    }

    func create(tool: String, owner: String, forTask: Bool = false) throws -> (job: Job, queuedAhead: Int) {
        lock.lock(); defer { lock.unlock() }
        var job = try newJob(tool: tool, owner: owner)
        job.forTask = forTask
        jobs[job.id] = job
        return (job, jobs.values.filter { $0.state == .queued && $0.id != job.id }.count)
    }

    /// A direct call that outlived its deadline keeps running as this job.
    func adopt(tool: String, owner: String) throws -> Job {
        lock.lock(); defer { lock.unlock() }
        var job = try newJob(tool: tool, owner: owner)
        job.state = .running
        job.started = Date()
        job.promoted = true
        jobs[job.id] = job
        return job
    }

    /// Called by the queue when the job's turn comes. False when it was
    /// cancelled in the meantime, in which case nothing runs.
    func markRunning(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var job = jobs[id], job.state == .queued else { return false }
        job.state = .running
        job.started = Date()
        jobs[id] = job
        return true
    }

    func progress(_ id: String, done: Int, total: Int?) {
        lock.lock(); defer { lock.unlock() }
        guard var job = jobs[id], job.state == .running else { return }
        job.progressDone = done
        job.progressTotal = total
        jobs[id] = job
    }

    func finish(_ id: String, text: String, isError: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard var job = jobs[id], !job.state.isFinished else { return }
        // A cancel that was honoured mid-way reports as cancelled; one the work
        // outran reports the real outcome, which is what the caller needs.
        if job.cancelRequested, isError, text.contains("CANCELLED:") {
            job.state = .cancelled
        } else {
            job.state = isError ? .failed : .done
        }
        job.finished = Date()
        job.text = text
        job.isError = isError
        jobs[id] = job
        lock.broadcast()
        persist(job)
    }

    /// A job is visible only to its owner: another node asking for the id gets
    /// "no such job", never a result its own scopes might not have shown it.
    func get(_ id: String, owner: String) throws -> Job {
        lock.lock(); defer { lock.unlock() }
        guard let job = jobs[id], job.owner == owner else {
            throw ToolError("No job \(id). Jobs are per caller and expire an hour after finishing.")
        }
        return job
    }

    /// Wait for a job to finish, up to `seconds`, then return it either way.
    func wait(_ id: String, owner: String, seconds: Int) throws -> Job {
        let until = Date().addingTimeInterval(TimeInterval(min(max(0, seconds), Self.maxWaitSeconds)))
        lock.lock(); defer { lock.unlock() }
        while true {
            guard let job = jobs[id], job.owner == owner else {
                throw ToolError("No job \(id). Jobs are per caller and expire an hour after finishing.")
            }
            if job.state.isFinished || Date() >= until { return job }
            _ = lock.wait(until: until)
        }
    }

    /// Queued: never runs. Running: the work stops at its next checkpoint
    /// (`CallDeadline.check`); the job reports `cancelRequested` until then.
    func cancel(_ id: String, owner: String) throws -> Job {
        lock.lock(); defer { lock.unlock() }
        guard var job = jobs[id], job.owner == owner else { throw ToolError("No job \(id).") }
        switch job.state {
        case .queued:
            job.state = .cancelled
            job.finished = Date()
            jobs[id] = job
            lock.broadcast()
            persist(job)
            return job
        case .running:
            job.cancelRequested = true
            jobs[id] = job
            return job
        default:
            throw ToolError("Job \(id) already finished (\(job.state.rawValue)).")
        }
    }

    func isCancelRequested(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return jobs[id]?.cancelRequested == true
    }

    func list(owner: String) -> [Job] {
        lock.lock(); defer { lock.unlock() }
        prune()
        return jobs.values.filter { $0.owner == owner }.sorted { $0.created < $1.created }
    }

    /// For `bridge_ping`.
    func counts() -> JSONObject {
        lock.lock(); defer { lock.unlock() }
        return ["queued": jobs.values.filter { $0.state == .queued }.count,
                "running": jobs.values.filter { $0.state == .running }.count]
    }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-Self.retention)
        for (id, job) in jobs where job.state.isFinished && (job.finished ?? job.created) < cutoff {
            remove(id)
        }
    }

    private func remove(_ id: String) {
        jobs.removeValue(forKey: id)
        if let directory { try? FileManager.default.removeItem(at: directory.appendingPathComponent(id + ".json")) }
    }

    // MARK: - Finished jobs on disk

    private func persist(_ job: Job) {
        guard let directory else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONSerialization.data(withJSONObject: job.record, options: [.sortedKeys])
            try data.write(to: directory.appendingPathComponent(job.id + ".json"), options: .atomic)
        } catch {
            if !warnedWrite {
                warnedWrite = true
                Log.warn("jobs: could not persist a finished job; results live in memory only")
            }
        }
    }

    private func load() {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let cutoff = Date().addingTimeInterval(-Self.retention)
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let record = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject,
                  let job = Job(record: record), (job.finished ?? job.created) >= cutoff else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            jobs[job.id] = job
        }
        if !jobs.isEmpty { Log.info("jobs: restored \(jobs.count) finished job(s)") }
    }
}
