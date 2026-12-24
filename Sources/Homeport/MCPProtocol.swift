import Foundation
import MCP

/// The MCP protocol layer, from the official MCP Swift SDK
/// (https://github.com/modelcontextprotocol/swift-sdk).
///
/// The SDK owns the wire: JSON-RPC framing, the `initialize` handshake and
/// version negotiation (and the stateless 2026-07-28 requests), `ping`, method
/// routing, and the stdio and Streamable HTTP formats. Homeport keeps everything
/// that makes it Homeport: every `tools/call` goes into `MCPServer.dispatch`, the
/// one chokepoint (lanes, deadlines, idempotency, `NoteGuard`, audit, the
/// untrusted envelope, jobs). Nothing in this file builds a tool result; it only
/// carries one between the SDK's types and Homeport's JSON.
///
/// Homeport has its own `Tool`, `Version` and `HTTPRequest`; the SDK's are
/// written `MCP.Tool`, `MCP.Version` and `MCP.HTTPRequest` here.
enum MCPProtocol {

    /// The protocol revisions the server answers, newest first: the SDK's
    /// defaults (stateless 2026-07-28, then the `initialize` revisions).
    /// `bridge_ping` reports them.
    static let protocolVersions = MCP.Version.stateless + MCP.Version.handshake

    /// A server whose `tools/list` and `tools/call` are `engine`'s. Only tools
    /// are declared, as before; `resources/list` and its templates still answer
    /// with empty lists for clients that ask anyway.
    static func makeServer(engine: MCPServer) async throws -> Server {
        let server = Server(name: "homeport", version: Version.current, capabilities: [.tools])
        await server.serveTasks(with: makeTasks())
        let advertised = engine.advertisedTools.map { tool -> JSONObject in
            guard slowTools.contains(tool.string("name") ?? "") else { return tool }
            var out = tool
            out["execution"] = ["taskSupport": "optional"]
            return out
        }
        let tools = try decode(ListTools.Result.self, from: ["tools": advertised])
        let noResources = try decode(ListResources.Result.self, from: ["resources": [Any]()])
        let noTemplates = try decode(ListResourceTemplates.Result.self, from: ["resourceTemplates": [Any]()])
        await server.setHandler(for: ListTools.self) { _, _ in tools }
        await server.setHandler(for: CallTool.self) { params, context in
            try await call(engine, params, context)
        }
        await server.setHandler(for: ListResources.self) { _, _ in noResources }
        await server.setHandler(for: ListResourceTemplates.self) { _, _ in noTemplates }
        return server
    }

    // MARK: - tools/call

    /// One `tools/call`, through `MCPServer.dispatch` exactly as the old
    /// transports sent it: same message, same caller, same progress sink.
    ///
    /// `runAsTask` runs the work inline, as always, unless the tool is one of
    /// `slowTools` and the client takes tasks. A task's work is a background job:
    /// the job budget, cancel and stored result are `bridge_job`'s, and a client
    /// that lost the task's id still finds the job there.
    static func call(_ engine: MCPServer, _ params: CallTool.Parameters,
                     _ context: Server.HandlerContext) async throws -> CallTool.Result {
        let (caller, shortcuts) = try caller(of: context)
        return try await context.runAsTask { task in
            try await run(engine, params, caller: caller, shortcuts: shortcuts, task)
        }
    }

    private static func run(_ engine: MCPServer, _ params: CallTool.Parameters, caller: String?,
                            shortcuts: ShortcutAccess.Context?, _ task: TaskContext) async throws -> CallTool.Result {
        var call = try jsonObject(params)
        let owner = Self.owner(caller, shortcuts)
        var job: String?
        if let id = task.taskID {
            TaskScopes.record(id, caller: caller, scopes: Auth.requiredScopes(
                forTool: params.name, arguments: MCPServer.arguments(in: call)))
            // A full job table must not fail a call that would have worked: it then keeps the direct deadline.
            job = (try? JobStore.shared.create(tool: params.name, owner: owner, forTask: true))?.job.id
            // The engine reports progress only for a token; a task shows it in its status either way.
            var meta = call.object("_meta") ?? [:]
            if meta["progressToken"] == nil { meta["progressToken"] = id }
            call["_meta"] = meta
            await task.setStatusMessage(job.map { "Working (background job \($0))" } ?? "Working")
        }
        let msg: JSONObject = [
            "jsonrpc": "2.0",
            "id": String(describing: task.handlerContext.requestID),
            "method": "tools/call",
            "params": call
        ]
        let jobID = job
        let progress = ProgressRelay(task)
        let reply: JSONObject? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let once = Once()
                engine.dispatch(msg, caller: caller, shortcutContext: shortcuts, job: jobID,
                                notify: { progress.send($0) },
                                beforeStart: { jobID.map { JobStore.shared.markRunning($0) } ?? true }) { reply in
                    if once.claim() { continuation.resume(returning: reply) }
                }
            }
        } onCancel: {
            // `tasks/cancel`, or the task expired. An ordinary call has no job and runs on, as before.
            if let jobID { _ = try? JobStore.shared.cancel(jobID, owner: owner) }
        }
        await progress.finish()
        if let jobID {
            guard let reply else { throw CancellationError() }   // cancelled before its turn came
            let (text, isError) = MCPServer.toolResult(reply)
            JobStore.shared.finish(jobID, text: text, isError: isError)
        }
        return try result(from: reply)
    }

    // MARK: - Tasks

    /// The tools that may run as tasks: the ones whose work can outlast a direct
    /// call's deadline. Not every tool, because at 2026-07-28 the server decides
    /// and a client waits out a poll interval for each task's result.
    static let slowTools: Set<String> = [
        "bridge_batch", "reminders_bulk_create", "reminders_bulk_update", "reminders_bulk_delete",
        "shortcuts_run", "shortcuts_build"
    ]

    /// The limits and the owner are the job store's: a task is visible only to the
    /// caller that made it (same node, same bearer token), like its job. No status
    /// notifications: every device shares the one HTTP server, and clients poll.
    private static func makeTasks() -> TaskManager {
        TaskManager(
            configuration: [
                .defaultTimeToLive(.seconds(JobStore.retention)),
                .maximumTimeToLive(.seconds(JobStore.retention)),
                .maximumActiveTasks(JobStore.maxJobs),
                .maximumActiveTasksPerPrincipal(JobStore.maxPendingPerOwner),
                .sendsStatusNotifications(false)
            ],
            principal: PrincipalResolver { context in
                guard let who = try? Self.caller(of: context) else { return nil }
                return Self.owner(who.0, who.1)
            })
    }

    /// The slot `bridge_job` files this caller's jobs under.
    private static func owner(_ caller: String?, _ shortcuts: ShortcutAccess.Context?) -> String {
        ShortcutAccess.with(shortcuts ?? .localOrNode(caller)) { BridgeTools.owner(caller) }
    }

    /// Who is calling. stdio carries no HTTP request: that is the local user, as
    /// before (`caller` nil, audited as "local"). Over HTTP, `HTTPTransport` has
    /// already refused a request without serve's identity headers and checked
    /// the node's scopes; this reads the same headers again for the name the
    /// audit log, idempotency slots and jobs are keyed by.
    static func caller(of context: Server.HandlerContext) throws -> (String?, ShortcutAccess.Context?) {
        guard let request = context.httpRequest else { return (nil, nil) }
        guard let identity = TailnetIdentity.resolve(
                userLogin: request.value(forHeader: "Tailscale-User-Login"),
                forwardedFor: request.value(forHeader: "X-Forwarded-For")) else {
            throw MCPError.invalidRequest("No Tailscale identity on this request.")
        }
        let who = Auth.nodeName(for: identity) ?? identity.address
        return (who, ShortcutAccess.Context(node: who, authorization: request.value(forHeader: "Authorization")))
    }

    /// The engine's JSON-RPC reply as the SDK's result, or its error thrown as
    /// the same JSON-RPC error (an unknown tool is still -32602).
    static func result(from reply: JSONObject?) throws -> CallTool.Result {
        guard let reply else { throw MCPError.internalError("The call produced no reply.") }
        if let error = reply.object("error") {
            throw try decode(MCPError.self, from: error)
        }
        guard let result = reply.object("result") else {
            throw MCPError.internalError("The call produced no result.")
        }
        return try decode(CallTool.Result.self, from: result)
    }

    // MARK: - Arguments sent as a string

    /// Some clients send `arguments` as a JSON string. Homeport has always read
    /// it as the object it holds; the SDK would refuse the call, so the
    /// transports fix the message before the SDK sees it. Returns nil when
    /// `msg` needs nothing.
    static func normalized(_ msg: JSONObject) -> JSONObject? {
        guard msg.string("method") == "tools/call", var params = msg.object("params"),
              params["arguments"] is String else { return nil }
        params["arguments"] = MCPServer.arguments(in: params)
        var out = msg
        out["params"] = params
        return out
    }

    /// `normalized` on one raw message or batch; anything else passes unchanged.
    static func normalizing(_ data: Data) -> Data {
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else { return data }
        if let msg = parsed as? JSONObject {
            guard let fixed = normalized(msg) else { return data }
            return (try? JSONSerialization.data(withJSONObject: fixed)) ?? data
        }
        guard let batch = parsed as? [Any] else { return data }
        var changed = false
        let fixed = batch.map { item -> Any in
            guard let msg = item as? JSONObject, let out = normalized(msg) else { return item }
            changed = true
            return out
        }
        return changed ? ((try? JSONSerialization.data(withJSONObject: fixed)) ?? data) : data
    }

    // MARK: - stdio

    /// Serve MCP over stdin/stdout until stdin closes, then exit once every
    /// request read has been answered. The main thread runs the main dispatch
    /// queue: MapKit and CoreLocation call back on it.
    static func serveStdio(engine: MCPServer) -> Never {
        Task {
            do {
                let server = try await makeServer(engine: engine)
                let session = StdioSession(MCP.StdioTransport())
                try await server.start(transport: session)
                do {
                    try await server.waitUntilFinished()
                } catch {
                    Log.warn("stdio: \(error)")
                }
                // Every call answers by its deadline, so this ends; the timer is
                // for a reply the SDK never sends.
                DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
                    Log.warn("stdin closed; replies still outstanding after 120 s, exiting")
                    exit(0)
                }
                await session.drained()
            } catch {
                Log.warn("stdio: could not start the MCP server: \(error)")
                exit(1)
            }
            Log.info("stdin closed; exiting")
            exit(0)
        }
        dispatchMain()
    }

    // MARK: - Streamable HTTP

    /// One HTTP exchange through `endpoint`. `HTTPTransport` calls this only for
    /// a POST to /mcp it has already screened, identified and authorized, with
    /// a body it re-serialized from the very parse it authorized.
    static func serveHTTP(_ endpoint: HTTPEndpoint, path: String, headers: [String: String],
                          body: Data) async -> (status: Int, headers: [String: String], body: Data) {
        let request = MCP.HTTPRequest(method: "POST", headers: headers, body: body, path: path)
        let response = await endpoint.respond(to: request)
        return (response.statusCode, response.headers, await bytes(of: response))
    }

    /// A response body as bytes. An SSE reply (progress before the result, for
    /// a client that accepts `text/event-stream`) ends with its response, so it
    /// is collected and sent whole, still as an event stream.
    static func bytes(of response: MCP.HTTPResponse, limit: Int = 32 << 20) async -> Data {
        switch response.body {
        case .empty:
            return Data()
        case .data(let data):
            return data
        case .stream(let stream):
            var out = Data()
            do {
                for try await chunk in stream {
                    out.append(chunk)
                    if out.count > limit { break }
                }
            } catch {
                Log.warn("http: response stream ended early: \(error)")
            }
            return out
        }
    }

    // MARK: - JSON

    static func decode<T: Decodable>(_ type: T.Type, from object: Any) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
    }

    static func jsonObject<T: Encodable>(_ value: T) throws -> JSONObject {
        guard let out = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? JSONObject else {
            throw MCPError.invalidParams("Expected a JSON object.")
        }
        return out
    }
}

/// The SDK's stateless Streamable HTTP transport, and the one `Server` behind it.
///
/// Stateless, as Homeport's HTTP always was: no `Mcp-Session-Id`, every POST
/// answered on its own, `initialize` answered for every client that sends it.
/// The validators are trimmed to the protocol-version check, because
/// `HTTPTransport` has already done the rest its own way: Origin (only a page on
/// this host), Content-Type, size limits, identity and scopes. Not requiring an
/// `Accept` header keeps plain `curl` callers such as `pipeline/selftest.sh`
/// working.
actor HTTPEndpoint {
    private let engine: MCPServer
    private let transport = StatelessHTTPServerTransport(
        validators: [ProtocolVersionValidator()], keepAliveInterval: nil)
    private var startup: Task<Server, Error>?

    init(engine: MCPServer) {
        self.engine = engine
    }

    func respond(to request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        // The first request starts the server; requests meanwhile wait for the same start.
        let startup = self.startup ?? Task { [engine, transport] in
            let server = try await MCPProtocol.makeServer(engine: engine)
            try await server.start(transport: transport)
            return server
        }
        self.startup = startup
        do {
            _ = try await startup.value
        } catch {
            if self.startup == startup { self.startup = nil }   // the next request tries again
            Log.warn("http: could not start the MCP server: \(error)")
            return MCP.HTTPResponse(statusCode: 500, headers: ["Content-Type": "application/json"],
                                    body: .data(Data(#"{"error":"The MCP server did not start."}"#.utf8)))
        }
        return await transport.handleRequest(request)
    }
}

/// The SDK's stdio transport, plus the two things Homeport did around it: a
/// string `arguments` is read as its object, and the process can tell when
/// every request read from stdin has been answered (`drained()`), so a client
/// that closes stdin right after its last request still gets every reply.
actor StdioSession: TransportWrapper {
    nonisolated let wrapped: any Transport
    private var stream: AsyncThrowingStream<Data, Swift.Error>?
    private var pending = Set<String>()
    private var inputEnded = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ wrapped: any Transport) {
        self.wrapped = wrapped
    }

    /// The same stream on every call, as `Transport` requires.
    func receive() async -> AsyncThrowingStream<Data, Swift.Error> {
        if let stream { return stream }
        let inner = await wrapped.receive()
        let (out, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        stream = out
        Task {
            do {
                for try await data in inner {
                    let message = MCPProtocol.normalizing(data)
                    self.track(message)              // before the server can answer it
                    continuation.yield(message)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            self.endInput()
        }
        return out
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        defer { settle(data) }
        try await wrapped.send(data, options: options)
    }

    /// stdin has ended and every request read from it was answered (or
    /// cancelled by the client, which gets no answer).
    var isDrained: Bool { inputEnded && pending.isEmpty }

    /// Returns once `isDrained`.
    func drained() async {
        if inputEnded && pending.isEmpty { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func track(_ data: Data) {
        for msg in Self.messages(in: data) {
            if msg["method"] as? String == "notifications/cancelled",
               let id = (msg["params"] as? JSONObject)?["requestId"] {
                pending.remove(Self.key(id))
            } else if msg["method"] != nil, let id = msg["id"], !(id is NSNull) {
                pending.insert(Self.key(id))
            }
        }
        resumeIfDrained()
    }

    private func settle(_ data: Data) {
        for msg in Self.messages(in: data) where msg["method"] == nil {
            if let id = msg["id"] { pending.remove(Self.key(id)) }
        }
        resumeIfDrained()
    }

    private func endInput() {
        inputEnded = true
        resumeIfDrained()
    }

    private func resumeIfDrained() {
        guard inputEnded, pending.isEmpty else { return }
        let ready = waiters
        waiters = []
        ready.forEach { $0.resume() }
    }

    private static func messages(in data: Data) -> [JSONObject] {
        let parsed = try? JSONSerialization.jsonObject(with: data)
        if let msg = parsed as? JSONObject { return [msg] }
        return (parsed as? [Any])?.compactMap { $0 as? JSONObject } ?? []
    }

    /// A JSON-RPC id as written: 1 and "1" are different requests.
    private static func key(_ id: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: [id])).map { String(decoding: $0, as: UTF8.self) } ?? "\(id)"
    }
}

/// Orders progress reports and sends them through the SDK before the result. A
/// task also shows the latest one as its status, which is what clients display.
private final class ProgressRelay: @unchecked Sendable {
    private let continuation: AsyncStream<(Double, Double?, String?)>.Continuation
    private let task: Task<Void, Never>

    init(_ call: TaskContext) {
        let (stream, continuation) = AsyncStream<(Double, Double?, String?)>.makeStream()
        self.continuation = continuation
        task = Task {
            for await (done, total, message) in stream {
                try? await call.reportProgress(done, total: total, message: message)
                guard call.isTask else { continue }
                await call.setStatusMessage("\(Int(done))" + (total.map { " of \(Int($0))" } ?? "") + " done"
                                            + (message.map { " (\($0))" } ?? ""))
            }
        }
    }

    /// A `notifications/progress` message from the engine's progress sink.
    func send(_ notification: JSONObject) {
        guard let params = notification.object("params"),
              let done = (params["progress"] as? NSNumber)?.doubleValue else { return }
        continuation.yield((done, (params["total"] as? NSNumber)?.doubleValue, params["message"] as? String))
    }

    func finish() async {
        continuation.finish()
        await task.value
    }
}

/// True exactly once, so a continuation is resumed exactly once.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
