import Foundation

/// Where a JSON-RPC response goes. Passed down the dispatch chain rather than
/// stored on the server: `MCPServer` is shared across transports, and a stdio
/// reply and an HTTP reply for two different callers must not race for one
/// mutable field.
typealias Responder = (JSONObject) -> Void

/// Minimal, dependency-free MCP server (JSON-RPC 2.0). Transport-agnostic: see
/// `StdioTransport` and `HTTPTransport` for the two ways in.
///
/// Transports enter through dispatch(), which owns lane selection and deadlines.
/// handle() is synchronous within a lane; shared caches protect their own state.
final class MCPServer {
    /// Newest first. The handshake answers with the client's version when it is
    /// one of these, otherwise with the newest; echoing an unknown version
    /// would claim features this server does not have.
    static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    private let tools: [Tool]
    private let toolIndex: [String: Tool]
    private let dispatcher: CallDispatcher

    /// Exposed for bridge_ping, so the advertised count comes from the real
    /// registry rather than a hand-maintained constant that can drift.
    static private(set) var registeredToolCount = 0

    /// Exposed for the test that asserts `Untrusted.toolTrust` covers the whole
    /// registry. Same reasoning as the count: a hand-maintained list of names
    /// would drift, and the drift is exactly what the test exists to catch.
    static private(set) var registeredToolNames: [String] = []

    /// Set by the server when `HOMEPORT_STRUCTURED_CONTENT=1`: results also
    /// carry `structuredContent`. Off by default because it doubles every
    /// payload, and the untrusted fence only guards the text block; the
    /// structured copy of an untrusted result is wrapped as {untrusted, data}.
    static let structuredContent = ProcessInfo.processInfo.environment["HOMEPORT_STRUCTURED_CONTENT"] == "1"

    init(tools override: [Tool]? = nil, dispatcher: CallDispatcher = .shared) {
        self.dispatcher = dispatcher
        let raw = override ?? (ReminderTools.all + CalendarTools.all + ContactTools.all
            + NotesTools.all + VoiceMemoTools.all
            + MessageTools.all + ShortcutsTools.all + MapsTools.all + FilesTools.all
            + AppleDocsTools.all + DiagnosticTools.all + BridgeTools.all)
        // Advertise `idempotencyKey` on every mutating tool and `fields` on
        // every list tool, and derive the MCP annotations from the scope tables.
        //
        // `idempotencyKey` was accepted from the start (stripped in
        // handleToolCall before the unknown-argument check), but appeared in
        // ZERO schemas -- so a client reading tools/list could not discover it,
        // and `additionalProperties: false` made it look forbidden. An
        // undocumented parameter is an absent one. Injected here rather than
        // hand-added to every schema so it cannot drift as tools are added.
        let all = raw.map { tool -> Tool in
            var schema = tool.inputSchema
            var props = schema.object("properties") ?? [:]
            if Auth.requiredScope(forTool: tool.name) != .read
                || Auth.actionScopes[tool.name]?.values.contains(where: { $0 != .read }) == true {
                props["idempotencyKey"] = Schema.string(
                    "Optional. Replaying the same key returns the ORIGINAL result with replayed:true "
                    + "instead of writing again, so a timed-out call can be retried safely. "
                    + "Cached in memory for 6 hours; not persisted across a server restart.")
            }
            if Projection.tools.contains(tool.name) {
                props["fields"] = Projection.schema
            }
            schema["properties"] = props
            return Tool(name: tool.name, description: tool.description,
                        inputSchema: schema, handler: tool.handler,
                        annotations: Self.annotations(for: tool.name, schema: schema))
        }
        self.tools = all
        self.toolIndex = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
        if override == nil {
            MCPServer.registeredToolCount = all.count
            MCPServer.registeredToolNames = all.map { $0.name }
        }
    }

    /// MCP tool annotations from the same tables `Auth` enforces, so a client's
    /// confirmation UI and the server's scope check cannot disagree. The worst
    /// action a tool offers decides: `reminders_lists` can delete a list, so it
    /// is not read-only even though its default action lists.
    static func annotations(for name: String, schema: JSONObject) -> JSONObject {
        func rank(_ s: Auth.Scope) -> Int {
            switch s {
            case .read: return 0; case .write: return 1; case .message, .run: return 2; case .destroy: return 3
            case .admin: return 4   // never on a tool; see CoreToolsTests
            }
        }
        let scopes = Auth.actionScopes[name].map { Array($0.values) } ?? [Auth.requiredScope(forTool: name)]
        let worst = scopes.max { rank($0) < rank($1) } ?? .write
        let props = Set((schema.object("properties") ?? [:]).keys)
        let confirms = !props.isDisjoint(with: ["confirmDelete", "confirmMerge", "confirmSend"])
        let title = name.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
        return [
            "title": title,
            "readOnlyHint": worst == .read,
            "destructiveHint": worst == .destroy || worst == .message || worst == .run || confirms,
            "idempotentHint": worst == .read,
            "openWorldHint": name.hasPrefix("maps_") || name.hasPrefix("shortcuts_")
                || name == "messages_send" || name == "appledocs_get" || name == "appledocs_frameworks"
        ]
    }

    /// Parse one raw JSON-RPC line and dispatch it. Shared by every transport so
    /// the parse-error behavior stays identical across them. `send` also
    /// carries progress notifications for a call that asked for them.
    func handleRawLine(_ raw: String, respondWith send: @escaping Responder,
                       completed: @escaping () -> Void = {}) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { completed(); return }
        guard let data = trimmed.data(using: .utf8),
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject else {
            emitParseError(trimmed, respondWith: send)
            completed()
            return
        }
        dispatch(msg, notify: send) { reply in
            if let reply { send(reply) }
            completed()
        }
    }

    /// Some clients double-encode arguments; budgets and handlers must agree.
    static func arguments(in params: JSONObject) -> JSONObject {
        let args = params.object("arguments") ?? [:]
        if args.isEmpty, let raw = params.string("arguments"),
           let data = raw.data(using: .utf8),
           let decoded = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject {
            return decoded
        }
        return args
    }

    // MARK: - Dispatch

    /// `notify` is where server-initiated messages (progress) go; only stdio
    /// has one. `job` marks a background job's own call.
    func dispatch(_ msg: JSONObject, caller: String? = nil, shortcutContext: ShortcutAccess.Context? = nil,
                  dispatcher: CallDispatcher? = nil, job: String? = nil,
                  notify: Responder? = nil,
                  beforeStart: @escaping () -> Bool = { true },
                  completion: @escaping (JSONObject?) -> Void) {
        let context = shortcutContext ?? ShortcutAccess.current ?? .localOrNode(caller)
        let started = Date()
        // A call made from inside a batch or job must not be promoted on its
        // own; its parent owns the outcome.
        let nested = CallDeadline.current != nil
        (dispatcher ?? self.dispatcher).submit(msg, caller: caller, work: {
            var reply: JSONObject?
            self.handle(msg, caller: caller, shortcutContext: context, job: job, notify: notify) { reply = $0 }
            return reply
        }, backgroundJob: job != nil,
           cancelled: { job.map { JobStore.shared.isCancelRequested($0) } ?? false },
           beforeStart: beforeStart,
           unavailable: { notesMessage, didStart, call in
            ShortcutAccess.with(context) {
                let params = msg.object("params") ?? [:]
                let name = params.string("name") ?? ""
                let args = Self.arguments(in: params)
                let mutating = Auth.requiredScopes(forTool: name, arguments: args) != [.read]
                var message = notesMessage ?? "TIMEOUT: Call exceeded its deadline. Try again in a moment."
                if didStart && mutating {
                    message += " The write may still complete. Check its result before retrying; reuse the same idempotencyKey if supplied."
                } else if didStart && job == nil && !nested,
                          let adopted = try? JobStore.shared.adopt(tool: name, owner: BridgeTools.owner(caller)),
                          call.adoptLate({ late in
                              let (text, isError) = Self.toolResult(late)
                              JobStore.shared.finish(adopted.id, text: text, isError: isError)
                          }) {
                    // A started read is not thrown away: it keeps running as a
                    // job, and the reply says where its result will be.
                    message = (notesMessage != nil ? "BUSY: Notes is slow." : "TIMEOUT: This read is slow.")
                        + " It is still running as background job \(adopted.id). Poll bridge_job "
                        + "{action: status, jobId: \"\(adopted.id)\", waitSeconds: \(JobStore.maxWaitSeconds)} "
                        + "and read it with action: result."
                } else if !didStart {
                    message += " This call did not start."
                }
                var reply: JSONObject = [:]
                self.respondTool(msg["id"], tool: name, args: args,
                                 caller: caller, started: started, outcome: .unavailable(message)) { reply = $0 }
                return reply
            }
        }, completion: completion)
    }

    /// `caller` is the enrolled node name when the request arrived over HTTP.
    /// stdio leaves it nil and audits as "local", which is accurate: reaching
    /// stdio already means being able to run this binary as the user.
    func handle(_ msg: JSONObject, caller: String? = nil, shortcutContext: ShortcutAccess.Context? = nil,
                job: String? = nil, notify: Responder? = nil, respondWith send: Responder) {
        ShortcutAccess.with(shortcutContext ?? ShortcutAccess.current ?? .localOrNode(caller)) {
            handleMessage(msg, caller: caller, job: job, notify: notify, respondWith: send)
        }
    }

    private func handleMessage(_ msg: JSONObject, caller: String?, job: String?,
                               notify: Responder?, respondWith send: Responder) {
        let method = msg.string("method") ?? ""
        let id = msg["id"]                       // nil for notifications
        let hasId = id != nil && !(id is NSNull)

        switch method {
        case "initialize":
            respond(id, result: initializeResult(msg), send)

        case "notifications/initialized", "notifications/cancelled", "initialized":
            return // notifications: no response

        case "ping":
            respond(id, result: JSONObject(), send)

        case "tools/list":
            respond(id, result: ["tools": tools.map { $0.advertised }], send)

        case "tools/call":
            let params = msg.object("params") ?? [:]
            // Keep tracking actual work even after its transport deadline.
            guard params.string("name") != "bridge_ping" else {
                return handleToolCall(id, params: params, caller: caller, send)
            }
            let token = params.object("_meta")?["progressToken"]
            let sink: Progress.Sink = { done, total, message in
                if let job { JobStore.shared.progress(job, done: done, total: total) }
                guard let token, let notify else { return }
                var p: JSONObject = ["progressToken": token, "progress": done]
                if let total { p["total"] = total }
                if let message { p["message"] = message }
                notify(["jsonrpc": "2.0", "method": "notifications/progress", "params": p])
            }
            var reply: JSONObject?
            Progress.with(sink) {
                reply = BridgeLoad.track(msg, caller: caller, job: job) {
                    var out: JSONObject?
                    handleToolCall(id, params: params, caller: caller) { out = $0 }
                    return out
                }
            }
            if let reply { send(reply) }

        case "resources/list":
            respond(id, result: ["resources": [Any]()], send)

        case "resources/templates/list":
            respond(id, result: ["resourceTemplates": [Any]()], send)

        default:
            if hasId {
                respondError(id, code: -32601, message: "Method not found: \(method)", send)
            }
        }
    }

    static func negotiatedProtocolVersion(_ requested: String?) -> String {
        if let requested, supportedProtocolVersions.contains(requested) { return requested }
        return supportedProtocolVersions[0]
    }

    private func initializeResult(_ msg: JSONObject) -> JSONObject {
        let params = msg.object("params") ?? [:]
        return [
            "protocolVersion": Self.negotiatedProtocolVersion(params.string("protocolVersion")),
            "capabilities": [
                "tools": JSONObject()
            ],
            // One source of truth. This used to be a hardcoded "1.0.0" while
            // `bridge_ping` reported `Version.current` -- so a client that read
            // the handshake and a client that pinged disagreed about which
            // server they were talking to.
            "serverInfo": [
                "name": "homeport",
                "version": Version.current
            ]
        ]
    }

    private func handleToolCall(_ id: Any?, params: JSONObject, caller: String?,
                                _ send: Responder) {
        let started = Date()
        let name = params.string("name") ?? ""
        var args = Self.arguments(in: params)
        guard let tool = toolIndex[name] else {
            respondError(id, code: -32602, message: "Unknown tool: \(name)", send)
            return
        }

        // `idempotencyKey` is accepted on every mutating tool and `fields` on
        // every list tool without the handlers knowing, so both are stripped
        // here -- before the unknown-argument check, which would otherwise
        // reject them, and before the handler, which should never see them.
        let idempotencyKey = args.string("idempotencyKey")
        args.removeValue(forKey: "idempotencyKey")
        var fields: [String]?
        if Projection.tools.contains(name) {
            fields = args.stringArray("fields")
            args.removeValue(forKey: "fields")
        }
        let mutating = Auth.requiredScope(forTool: name, arguments: args) != .read

        // Recheck before replay as well as execution: revoked callers cannot read cached output.
        if name == "shortcuts_run" {
            do { try ShortcutAccess.authorize(args.string("name") ?? "") }
            catch let error as ToolError {
                respondTool(id, tool: name, args: args, caller: caller, started: started,
                            outcome: .failure(error.message, nil), send)
                return
            } catch {
                respondTool(id, tool: name, args: args, caller: caller, started: started,
                            outcome: .failure("Shortcut access refused; nothing ran.", nil), send)
                return
            }
        }

        if let idempotencyKey, mutating,
           !Idempotency.begin(key: idempotencyKey, caller: caller) {
            respondTool(id, tool: name, args: args, caller: caller, started: started,
                        outcome: .unavailable("BUSY: A call with this idempotencyKey is still running. Try again in a moment."), send)
            return
        }
        defer {
            if let idempotencyKey, mutating { Idempotency.end(key: idempotencyKey, caller: caller) }
        }

        if let idempotencyKey, mutating {
            switch Idempotency.replay(key: idempotencyKey, tool: name, caller: caller, args: args) {
            case .miss:
                break
            case .hit(let cached):
                Log.info("idempotency: replaying cached result")
                respondTool(id, tool: name, args: args, caller: caller, started: started,
                            outcome: .replayed(cached), send)
                return
            case .conflict(let previousTool):
                respondTool(id, tool: name, args: args, caller: caller, started: started,
                            outcome: .failure(
                                "idempotencyKey was already used for a different call ("
                                + (previousTool == name ? "\(name) with other arguments" : previousTool)
                                + "), so nothing was done. Use a new key for a new write.", nil), send)
                return
            }
        }
        // Reject unknown arguments instead of ignoring them.
        //
        // The schemas already say `additionalProperties: false`, but nothing
        // enforced it: a caller that guessed `query:` where the tool wanted
        // `search:` had its argument silently dropped and got an unfiltered
        // result back, which looks like success. A model cannot self-correct
        // from that -- it has no signal anything went wrong.
        if let unknown = unknownArguments(args, for: tool) {
            respondTool(id, tool: name, args: args, caller: caller, started: started,
                        outcome: .failure(unknown, nil), send)
            return
        }

        do {
            let raw: Any
            switch name {
            // Run here, not in a handler: a nested call needs the caller's
            // identity and the chokepoint, which only the server has.
            case "bridge_batch": raw = try batch(args, caller: caller)
            case "bridge_job": raw = try job(args, caller: caller)
            default: raw = try tool.handler(args)
            }
            respondTool(id, tool: name, args: args, caller: caller, started: started,
                        outcome: .result(raw), fields: fields,
                        recordAs: mutating ? idempotencyKey : nil, send)
        } catch let refusal as NotesLane.Refusal {
            respondTool(id, tool: name, args: args, caller: caller, started: started,
                        outcome: .unavailable(refusal.message + " The AppleScript fallback did not start."), send)
        } catch let error as ToolError {
            respondTool(id, tool: name, args: args, caller: caller, started: started,
                        outcome: .failure(error.message, error.hint), send)
        } catch {
            respondTool(id, tool: name, args: args, caller: caller, started: started,
                        outcome: .failure(error.localizedDescription, nil), send)
        }
    }

    /// Returns a human-readable complaint when `args` contains keys the tool's
    /// schema does not declare, or nil when everything is recognised.
    private func unknownArguments(_ args: JSONObject, for tool: Tool) -> String? {
        guard let properties = tool.inputSchema.object("properties") else { return nil }
        let known = Set(properties.keys)
        let unknown = args.keys.filter { !known.contains($0) }.sorted()
        guard !unknown.isEmpty else { return nil }

        let accepted = known.sorted().joined(separator: ", ")
        let plural = unknown.count == 1 ? "argument" : "arguments"
        return "Unknown \(plural) for \(tool.name): \(unknown.joined(separator: ", ")). "
            + (accepted.isEmpty ? "This tool takes no arguments."
                                : "Accepted arguments: \(accepted).")
    }

    // MARK: - Batches and jobs

    /// One nested call, through the chokepoint: the same argument check, the
    /// same guards, its own audit record and idempotency slot. Returns exactly
    /// what a direct caller would have seen -- the content text and whether it
    /// was an error -- so a batch or job result can carry it verbatim.
    func callTool(_ name: String, arguments: JSONObject, caller: String?) -> (text: String, isError: Bool) {
        let done = DispatchSemaphore(value: 0)
        var out = (text: "Error: no response", isError: true)
        dispatch(["method": "tools/call", "params": ["name": name, "arguments": arguments]], caller: caller) { reply in
            out = Self.toolResult(reply)
            done.signal()
        }
        done.wait()
        return out
    }

    private static func toolResult(_ reply: JSONObject?) -> (text: String, isError: Bool) {
        if let error = reply?.object("error") {
            return ("Error: " + (error.string("message") ?? "unknown error"), true)
        }
        guard let result = reply?.object("result") else { return ("Error: no response", true) }
        return ((result["content"] as? [JSONObject])?.first?.string("text") ?? "",
                result.bool("isError") ?? false)
    }

    private func batch(_ args: JSONObject, caller: String?) throws -> Any {
        guard let raw = args.array("calls"), !raw.isEmpty else {
            throw ToolError("`calls` must be a non-empty array of {tool, arguments}.")
        }
        guard raw.count <= BridgeTools.maxBatchCalls else {
            throw ToolError("A batch holds at most \(BridgeTools.maxBatchCalls) calls; got \(raw.count). Split it.")
        }
        // Every entry is checked before the first one runs, so a typo in call
        // 12 is reported while nothing has been written yet.
        let calls = try BridgeTools.validate(calls: raw, known: Set(toolIndex.keys))
        let stopOnError = args.bool("stopOnError") ?? false

        var results: [JSONObject] = []
        var failed = 0, skipped = 0
        for (index, call) in calls.enumerated() {
            // A timed-out or cancelled batch must never start a later write.
            try CallDeadline.check()
            if stopOnError && failed > 0 {
                results.append(["index": index, "tool": call.tool, "skipped": true])
                skipped += 1
                continue
            }
            let (text, isError) = callTool(call.tool, arguments: call.arguments, caller: caller)
            results.append(["index": index, "tool": call.tool, "isError": isError, "result": text])
            if isError { failed += 1 }
            Progress.report(index + 1, of: calls.count, call.tool)
        }
        var out: JSONObject = [
            "count": calls.count,
            "succeeded": calls.count - failed - skipped,
            "failed": failed,
            "results": results
        ]
        if skipped > 0 {
            out["skipped"] = skipped
            out["note"] = "Stopped at the first failure (stopOnError); the skipped calls did not run."
        }
        return out
    }

    private func job(_ args: JSONObject, caller: String?) throws -> Any {
        let owner = BridgeTools.owner(caller)
        let store = JobStore.shared
        func jobId() throws -> String { try requireString(args, "jobId", "the id that start returned") }
        /// The job, after an optional wait for it to finish.
        func fetch() throws -> JobStore.Job {
            let id = try jobId()
            guard let wait = args.int("waitSeconds"), wait > 0 else { return try store.get(id, owner: owner) }
            return try store.wait(id, owner: owner, seconds: wait)
        }

        switch args.string("action") ?? "" {
        case "start":
            let tool = try requireString(args, "tool", "the tool to run")
            guard toolIndex[tool] != nil else { throw ToolError("Unknown tool: \(tool)") }
            guard tool != "bridge_job" else { throw ToolError("A job cannot start another job.") }
            if args["arguments"] != nil, args.object("arguments") == nil {
                throw ToolError("`arguments` must be an object.")
            }
            let arguments = args.object("arguments") ?? [:]
            let (job, queuedAhead) = try store.create(tool: tool, owner: owner)
            // The job has its own budget, independent of the short start request.
            let context = ShortcutAccess.current
            BridgeQueue.background.async {
                self.dispatch(["method": "tools/call", "params": ["name": tool, "arguments": arguments]],
                              caller: caller, shortcutContext: context, job: job.id, beforeStart: { store.markRunning(job.id) }) { reply in
                    guard let reply else { return } // cancelled before admission
                    let (text, isError) = Self.toolResult(reply)
                    store.finish(job.id, text: text, isError: isError)
                }
            }
            return [
                "jobId": job.id, "tool": tool, "state": JobStore.State.queued.rawValue,
                "queuedAhead": queuedAhead,
                "note": "Poll with action: status (waitSeconds long-polls), then read the outcome with action: result."
            ] as JSONObject

        case "status":
            return try fetch().json(withResult: false)

        case "result":
            let job = try fetch()
            guard job.state.isFinished else {
                var out = job.json(withResult: false)
                out["note"] = "Not finished yet; poll action: status."
                return out
            }
            return job.json(withResult: true)

        case "list":
            let jobs = store.list(owner: owner)
            return ["count": jobs.count, "jobs": jobs.map { $0.json(withResult: false) }] as JSONObject

        case "cancel":
            let job = try store.cancel(jobId(), owner: owner)
            var out = job.json(withResult: false)
            if job.state == .running {
                out["note"] = "Cancel requested. The job stops at its next item; an Apple Event already "
                    + "in flight finishes first. Poll action: status for the final state."
            }
            return out

        default:
            throw ToolError("`action` must be one of start, status, result, list, cancel.")
        }
    }

    // MARK: - Output

    /// What a tool call produced, before any guard has seen it.
    private enum ToolOutcome {
        /// A fresh handler result.
        case result(Any)
        /// A stored result served for a repeated `idempotencyKey`.
        case replayed(Any)
        /// An error message, without the "Error: " prefix, and an optional hint.
        case failure(String, String?)
        /// Fixed server text only: must not ask a busy Notes app to scrub a deadline.
        case unavailable(String)
    }

    /// The one place a tool's output reaches a caller, and the only place the
    /// guards are applied.
    ///
    /// `handleToolCall` used to build a `content` block at five separate exits,
    /// and three of them -- the error paths -- bypassed `NoteGuard` entirely.
    /// That was a real leak, not a tidiness problem: an untargeted `notes_query`
    /// builds an error listing every folder name, which escaped through the
    /// `ToolError` branch without ever meeting the guard. So callers hand over
    /// the RAW outcome and every guard is applied here: `NoteGuard.filter` on
    /// results and replays, `NoteGuard.scrubError` on failures, then the audit
    /// record and the untrusted envelope on everything. A new exit inherits all
    /// of them by construction, because there is no other way to respond.
    ///
    /// Idempotency records the FILTERED value, and only for successes: caching
    /// a failure would make a legitimate retry-after-fix return the stale error
    /// forever. A replay is filtered again anyway, because the protected set may
    /// have grown since it was stored. Wrapping happens on the serialized string,
    /// so a replay re-serializes and wraps exactly once. `fields` projection
    /// comes after the guard, so it can never widen what the guard allowed.
    private func respondTool(_ id: Any?, tool: String, args: JSONObject, caller: String?,
                             started: Date, outcome: ToolOutcome, fields: [String]? = nil,
                             recordAs idempotencyKey: String? = nil,
                             _ send: Responder) {
        let text: String
        let isError: Bool
        var structured: Any?
        switch outcome {
        case .result(let raw):
            var value = NoteGuard.filter(tool: tool, args: args, value: raw)
            if let idempotencyKey {
                Idempotency.record(key: idempotencyKey, tool: tool, caller: caller, args: args,
                                   result: value)
            }
            value = Projection.apply(fields, to: value)
            text = JSON.text(value)
            structured = value
            isError = false
        case .replayed(let cached):
            let value = NoteGuard.filter(tool: tool, args: args, value: cached)
            // Mark it so a caller can tell a replay from a fresh write rather
            // than concluding it somehow succeeded twice.
            if var obj = value as? JSONObject {
                obj["replayed"] = true
                obj["note"] = "This is the stored result of an earlier call with the same "
                    + "idempotencyKey. No new write was performed."
                text = JSON.text(obj)
                structured = obj
            } else {
                text = JSON.text(value)
                structured = value
            }
            isError = false
        case .unavailable(let message):
            text = "Error: " + message
            isError = true
        case .failure(let message, let hint):
            let scrubbed = NoteGuard.scrubError(tool: tool, args: args, message: message)
            // A hint is fixed server text; it only stays when the message did.
            text = "Error: " + scrubbed + (scrubbed == message ? (hint.map { "\nHint: \($0)" } ?? "") : "")
            isError = true
        }

        AuditLog.record(tool: tool,
                        caller: caller,
                        transport: caller == nil ? "stdio" : "http",
                        outcome: isError ? "error" : "ok",
                        ms: Int(Date().timeIntervalSince(started) * 1000),
                        detail: AuditLog.detail(tool: tool, args: args))
        var result: JSONObject = [
            "content": [["type": "text", "text": Untrusted.envelope(tool: tool, text: text)]],
            "isError": isError
        ]
        if Self.structuredContent, let structured = structured as? JSONObject {
            if case .trusted = Untrusted.trust(forTool: tool) {
                result["structuredContent"] = structured
            } else {
                result["structuredContent"] = ["untrusted": true, "data": structured] as JSONObject
            }
        }
        respond(id, result: result, send)
    }

    private func respond(_ id: Any?, result: JSONObject, _ send: Responder) {
        var msg: JSONObject = ["jsonrpc": "2.0", "result": result]
        msg["id"] = (id == nil || id is NSNull) ? NSNull() : id!
        send(msg)
    }

    private func respondError(_ id: Any?, code: Int, message: String, _ send: Responder) {
        var msg: JSONObject = [
            "jsonrpc": "2.0",
            "error": ["code": code, "message": message]
        ]
        msg["id"] = (id == nil || id is NSNull) ? NSNull() : id!
        send(msg)
    }

    /// A line that failed to parse as JSON used to be dropped silently, which
    /// made a malformed request (e.g. an unescaped quote in a title/notes value
    /// that broke the client's JSON) look like a hang or a mysteriously missing
    /// field. Instead, surface an explicit JSON-RPC parse error, correlating it
    /// to the request id when we can still recover it from the raw text.
    private func emitParseError(_ raw: String, respondWith send: Responder) {
        Log.warn("JSON parse error; request content withheld")
        respondError(recoverId(raw), code: -32700, message:
            "Parse error: message was not valid JSON. A likely cause is an argument value " +
            "containing an unescaped control character or double-quote that truncated the JSON. " +
            "Re-send with proper JSON string escaping.", send)
    }

    /// Best-effort extraction of `"id": <number|string>` from an unparseable
    /// line so the error can still be correlated by the client.
    private func recoverId(_ raw: String) -> Any? {
        guard let keyRange = raw.range(of: #""id"\s*:\s*"#, options: .regularExpression) else { return nil }
        let rest = raw[keyRange.upperBound...]
        if let num = rest.range(of: #"^-?\d+"#, options: .regularExpression) {
            return Int(rest[num])
        }
        if let str = rest.range(of: #"^"([^"\\]*)""#, options: .regularExpression) {
            return String(rest[str].dropFirst().dropLast())
        }
        return nil
    }
}
