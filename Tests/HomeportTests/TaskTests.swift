import XCTest
import MCP
@testable import Homeport

/// Slow tools run as MCP tasks for clients that take them. A task keeps a result
/// around after its call, so most of this is about who may read or cancel it.
/// Over HTTP every message is its own connection, as in the bridge: nothing is
/// open while a task's work runs.
final class TaskTests: XCTestCase {

    private static let tasksExtension = "io.modelcontextprotocol/tasks"

    private func tool(_ name: String, handler: @escaping (JSONObject) throws -> Any) -> Homeport.Tool {
        Homeport.Tool(name: name, description: "Test", inputSchema: Schema.object([:]), handler: handler)
    }

    /// Direct calls get 0.2 s here, so work that outlasts it shows the job budget.
    private func endpoint(_ tools: [Homeport.Tool]) -> HTTPEndpoint {
        let dispatcher = CallDispatcher(notes: NotesLane(), eventKit: DispatchQueue(label: "test.tasks"),
                                        readBudget: 0.2, writeBudget: 0.2)
        return HTTPEndpoint(engine: MCPServer(tools: tools + BridgeTools.all, dispatcher: dispatcher))
    }

    /// One 2026-07-28 request on a connection of its own; returns the whole JSON-RPC reply.
    private func send(_ endpoint: HTTPEndpoint, _ method: String, _ params: JSONObject, from address: String = "100.64.0.10",
                      bearer: String? = nil, takesTasks: Bool = true) async throws -> JSONObject {
        var params = params
        let extensions: JSONObject = takesTasks ? [Self.tasksExtension: [:] as JSONObject] : [:]
        params["_meta"] = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": ["extensions": extensions] as JSONObject
        ] as JSONObject
        var headers = ["tailscale-user-login": "you@github", "x-forwarded-for": address,
                       "content-type": "application/json",
                       "mcp-protocol-version": "2026-07-28", "mcp-method": method]
        headers["mcp-name"] = params.string("name") ?? params.string("taskId")
        if let bearer { headers["authorization"] = "Bearer \(bearer)" }
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": method, "params": params] as JSONObject)
        let reply = await MCPProtocol.serveHTTP(endpoint, path: "/mcp", headers: headers, body: body)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: reply.body) as? JSONObject,
                             String(decoding: reply.body, as: UTF8.self))
    }

    /// `tasks/get` until the task is finished, or shows `message`.
    private func poll(_ endpoint: HTTPEndpoint, _ id: String, until message: String? = nil) async throws -> JSONObject {
        for _ in 0..<200 {
            let reply = try await send(endpoint, "tasks/get", ["taskId": id])
            let task = try XCTUnwrap(reply.object("result"), "\(reply)")
            if let message, task.string("statusMessage") == message { return task }
            if task.string("status") != "working" { return task }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ToolError("The task did not get there in time.")
    }

    private func text(_ result: JSONObject?) -> String {
        (result?["content"] as? [JSONObject])?.first?.string("text") ?? ""
    }

    func testASlowToolReportsProgressAndItsResultWaitsForTheClientToComeBack() async throws {
        let release = DispatchSemaphore(value: 0)
        let endpoint = endpoint([tool("reminders_bulk_create") { _ in
            Progress.report(1, of: 2)
            _ = release.wait(timeout: .now() + 10)
            return ["created": 2]
        }])
        let reply = try await send(endpoint, "tools/call", ["name": "reminders_bulk_create", "arguments": [:] as JSONObject])
        let created = try XCTUnwrap(reply.object("result"), "\(reply)")
        XCTAssertEqual(created.string("resultType"), "task")
        let id = try XCTUnwrap(created.string("taskId"))
        _ = try await poll(endpoint, id, until: "1 of 2 done")

        // No connection is open now. The work outlasts the direct deadline and its result is kept.
        try await Task.sleep(for: .milliseconds(400))
        release.signal()
        let done = try await poll(endpoint, id)
        XCTAssertEqual(done.string("status"), "completed")
        XCTAssertTrue(text(done.object("result")).contains("created"), "\(done)")

        // A client that lost the task's id too finds the same work as a job.
        let listed = try await send(endpoint, "tools/call", ["name": "bridge_job", "arguments": ["action": "list"] as JSONObject])
        let jobs = try XCTUnwrap(testPayload(text(listed.object("result")))?["jobs"] as? [JSONObject])
        XCTAssertTrue(jobs.contains { $0.string("tool") == "reminders_bulk_create" && $0.string("state") == "done" }, "\(jobs)")
    }

    func testAnotherDeviceOrTokenCannotReadOrCancelATask() async throws {
        let release = DispatchSemaphore(value: 0)
        let endpoint = endpoint([tool("shortcuts_build") { _ in
            _ = release.wait(timeout: .now() + 10)
            return ["private": "outcome"]
        }])
        let created = try await send(endpoint, "tools/call", ["name": "shortcuts_build", "arguments": [:] as JSONObject])
        let id = try XCTUnwrap(created.object("result")?.string("taskId"))
        let unknown = "00000000000000000000000000000000"
        func refusals() async throws {
            for (address, bearer) in [("100.64.0.20", nil), ("100.64.0.10", "other-token")] as [(String, String?)] {
                for method in ["tasks/get", "tasks/cancel"] {
                    let foreign = try await send(endpoint, method, ["taskId": id], from: address, bearer: bearer)
                    let missing = try await send(endpoint, method, ["taskId": unknown], from: address, bearer: bearer)
                    XCTAssertNil(foreign["result"], "\(foreign)")
                    XCTAssertEqual(foreign.object("error")?.int("code"), -32602)
                    // The same answer as for a task that does not exist.
                    XCTAssertEqual(foreign.object("error")?.string("message")?.replacingOccurrences(of: id, with: ""),
                                   missing.object("error")?.string("message")?.replacingOccurrences(of: unknown, with: ""))
                }
            }
        }
        try await refusals()
        release.signal()
        let done = try await poll(endpoint, id)
        XCTAssertEqual(done.string("status"), "completed", "the foreign cancel did nothing")
        try await refusals()   // and the finished result is as private
    }

    func testCancellingATaskStopsTheWork() async throws {
        let stopped = expectation(description: "the handler saw the cancel")
        let endpoint = endpoint([tool("reminders_bulk_update") { _ in
            Progress.report(0, of: 9)
            for _ in 0..<500 {
                do { try CallDeadline.check() } catch { stopped.fulfill(); throw error }
                Thread.sleep(forTimeInterval: 0.01)
            }
            return ["updated": 9]
        }])
        let created = try await send(endpoint, "tools/call", ["name": "reminders_bulk_update", "arguments": [:] as JSONObject])
        let id = try XCTUnwrap(created.object("result")?.string("taskId"))
        _ = try await poll(endpoint, id, until: "0 of 9 done")
        let cancelled = try await send(endpoint, "tasks/cancel", ["taskId": id])
        XCTAssertNil(cancelled["error"], "\(cancelled)")
        await fulfillment(of: [stopped], timeout: 3)
        let after = try await poll(endpoint, id)
        XCTAssertEqual(after.string("status"), "cancelled")
        XCTAssertNil(after["result"])
    }

    func testClientsWithoutTasksAndFastToolsAnswerDirectly() async throws {
        let endpoint = endpoint([tool("reminders_bulk_create") { _ in ["created": 1] }, tool("calendar_query") { _ in ["events": []] }])
        for (name, takesTasks) in [("reminders_bulk_create", false), ("calendar_query", true)] {
            let reply = try await send(endpoint, "tools/call", ["name": name, "arguments": [:] as JSONObject], takesTasks: takesTasks)
            let result = try XCTUnwrap(reply.object("result"), "\(reply)")
            XCTAssertNil(result["taskId"], name)
            XCTAssertFalse(text(result).isEmpty, name)
        }
    }

    /// 2025-11-25, where the client asks for the task.
    func testAHandshakeClientMayAskForATask() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = try await MCPProtocol.makeServer(engine: MCPServer())
        try await server.start(transport: serverTransport)
        let client = Client(name: "homeport-tests", version: "1.0.0", configuration: Client.Configuration(
            protocolMode: .handshake, tasks: .init(augmentation: .whenSupported)))
        _ = try await client.connect(transport: clientTransport)
        let listed = try MCPProtocol.jsonObject(try await client.listTools())
        let offered = (listed["tools"] as? [JSONObject] ?? []).filter { $0.object("execution")?.string("taskSupport") == "optional" }
        XCTAssertEqual(Set(offered.compactMap { $0.string("name") }), MCPProtocol.slowTools, "every slow tool is a real tool")
        let result = try MCPProtocol.jsonObject(try await client.callTool(
            name: "bridge_batch", arguments: ["calls": [["tool": "bridge_ping"]]]))
        XCTAssertNotNil(result.object("_meta")?[MetaKey.relatedTask], "it ran as a task")
        XCTAssertTrue(text(result).contains("toolCount"), text(result))
        await client.disconnect()
        await server.stop()
    }

    /// The gate before the SDK: enrollment, and the scopes the task's call needed.
    func testANodeThatLostTheScopeLosesTheTask() {
        let caller = TailnetIdentity.Caller(address: "100.100.100.100", userLogin: "owner@example")
        func allowed(_ method: String, _ params: JSONObject, _ scopes: [String], node: String = "laptop") -> Bool {
            let policy = Auth.parsePolicy([
                "allowedUsers": ["owner@example"],
                "nodes": [node: ["address": "100.100.100.100", "scopes": scopes] as JSONObject] as JSONObject
            ])
            return (try? Auth.authorize(["jsonrpc": "2.0", "id": 1, "method": method, "params": params],
                                        as: caller, policy: policy)) != nil
        }
        let id = UUID().uuidString
        TaskScopes.record(id, caller: "laptop", scopes: [.read, .write])
        for method in ["tasks/get", "tasks/result", "tasks/cancel"] {
            XCTAssertTrue(allowed(method, ["taskId": id], ["read", "write"]), method)
            XCTAssertFalse(allowed(method, ["taskId": id], ["read"]), method)
            // Not its task: passed on, for the SDK to answer as unknown.
            XCTAssertTrue(allowed(method, ["taskId": id], ["read"], node: "phone"), method)
        }
        let listen: JSONObject = ["notifications": ["taskIds": [id]] as JSONObject]
        XCTAssertTrue(allowed("subscriptions/listen", listen, ["read", "write"]))
        XCTAssertFalse(allowed("subscriptions/listen", listen, ["read"]))
        let stranger = TailnetIdentity.Caller(address: "100.64.0.30", userLogin: "owner@example")
        let policy = Auth.parsePolicy(["allowedUsers": ["owner@example"], "nodes": [:] as JSONObject])
        XCTAssertThrowsError(try Auth.authorize(["method": "tasks/get", "params": ["taskId": id] as JSONObject], as: stranger, policy: policy))
    }

    func testFinishedTaskJobsMakeRoomForNewOnes() throws {
        let store = JobStore()
        for _ in 0..<JobStore.maxJobs {
            let job = try store.create(tool: "bridge_batch", owner: "stdio", forTask: true).job
            XCTAssertTrue(store.markRunning(job.id))
            store.finish(job.id, text: "{}", isError: false)
        }
        XCTAssertNoThrow(try store.create(tool: "bridge_ping", owner: "stdio"))
        XCTAssertEqual(store.list(owner: "stdio").count, JobStore.maxJobs)
    }
}
