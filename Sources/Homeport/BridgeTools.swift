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
        caller.map { "http:\($0)" } ?? "stdio"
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
        a client will wait: voicememos_transcribe, voicememos_summarize, shortcuts_run, reminders_route, \
        or a bridge_batch. `action: start` \
        with `tool` and `arguments` queues the call and returns a `jobId` at once; the call then \
        runs on its domain lane with the same checks and audit record. Background work has a \
        20-minute deadline including queue time, shared with any batch children; start/status \
        requests keep their normal transport deadlines. Poll with `action: status`; read the \
        outcome with `action: result` (the \
        tool's result or error text, exactly as a direct call would have returned it); see your \
        jobs with `action: list`; drop one that has not started with `action: cancel` (a running \
        job cannot be interrupted). Jobs belong to the caller that started them, live in memory \
        only (a bridge restart loses them), and finished ones are kept for an hour. Over the \
        tailnet, starting a job needs the scope of the tool it runs.
        """,
        inputSchema: Schema.object([
            "action": Schema.string("What to do", enumValues: ["start", "status", "result", "list", "cancel"]),
            "tool": Schema.string("start: the tool to run (any tool except bridge_job)"),
            "arguments": Schema.freeObject("start: that tool's arguments, exactly as for a direct call"),
            "jobId": Schema.string("status, result, cancel: the id that start returned")
        ], required: ["action"]),
        handler: { _ in throw ToolError("bridge_job is run by the server itself.") }
    )
}

/// The jobs `bridge_job` has started: in memory, bounded, per owner.
///
/// In memory for the same reason `Idempotency` is: a durable record of a write
/// that may or may not have landed before a crash is its own lie. A job that
/// matters is one whose result the caller reads back; a restart loses the job
/// and the caller's next `status` says so.
final class JobStore {
    static let shared = JobStore()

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
            if withResult, let text {
                out["isError"] = isError
                out["result"] = text
            }
            return out
        }
    }

    /// How long a finished job stays readable.
    static let retention: TimeInterval = 3600
    /// Across every owner, finished ones included.
    static let maxJobs = 200
    /// Queued or running, per owner: a client stuck in a start loop cannot
    /// fill the queue for everyone else.
    static let maxPendingPerOwner = 20

    static let stamp = ISO8601DateFormatter()

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]

    func create(tool: String, owner: String) throws -> (job: Job, queuedAhead: Int) {
        lock.lock(); defer { lock.unlock() }
        prune()
        let pending = jobs.values.filter { !$0.state.isFinished }
        guard pending.filter({ $0.owner == owner }).count < Self.maxPendingPerOwner else {
            throw ToolError("You already have \(Self.maxPendingPerOwner) jobs queued or running. "
                            + "Wait for some to finish (action: list) before starting more.")
        }
        guard jobs.count < Self.maxJobs else {
            throw ToolError("The job table is full (\(Self.maxJobs)). Finished jobs expire after an hour.")
        }
        let job = Job(id: String(UUID().uuidString.prefix(12)).lowercased(), tool: tool, owner: owner, created: Date())
        jobs[job.id] = job
        return (job, pending.filter { $0.state == .queued }.count)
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

    func finish(_ id: String, text: String, isError: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard var job = jobs[id], !job.state.isFinished else { return }
        job.state = isError ? .failed : .done
        job.finished = Date()
        job.text = text
        job.isError = isError
        jobs[id] = job
    }

    /// A job is visible only to its owner: another node asking for the id gets
    /// "no such job", never a result its own scopes might not have shown it.
    func get(_ id: String, owner: String) throws -> Job {
        lock.lock(); defer { lock.unlock() }
        guard let job = jobs[id], job.owner == owner else {
            throw ToolError("No job \(id). Jobs are per caller, kept in memory, and expire an hour after "
                            + "finishing; a bridge restart loses them.")
        }
        return job
    }

    func cancel(_ id: String, owner: String) throws -> Job {
        lock.lock(); defer { lock.unlock() }
        guard var job = jobs[id], job.owner == owner else { throw ToolError("No job \(id).") }
        switch job.state {
        case .queued:
            job.state = .cancelled
            job.finished = Date()
            jobs[id] = job
            return job
        case .running:
            throw ToolError("Job \(id) is already running and cannot be interrupted; it will finish on its own.")
        default:
            throw ToolError("Job \(id) already finished (\(job.state.rawValue)).")
        }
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
            jobs.removeValue(forKey: id)
        }
    }
}
