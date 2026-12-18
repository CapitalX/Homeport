import XCTest
import MCP
@testable import Homeport

/// The protocol layer is the MCP Swift SDK (`MCPProtocol`). These tests drive
/// Homeport the way a client does, through the SDK's own `Client` over an
/// in-memory pair, and its Streamable HTTP endpoint with raw requests.
///
/// Homeport and the SDK both have a `Tool` and a `Version`; this file names them
/// `Homeport.Tool` and `MCP.Version`.
final class SDKProtocolTests: XCTestCase {

    private func connect(_ engine: MCPServer = MCPServer(),
                         wrap: (InMemoryTransport) -> any Transport = { $0 })
        async throws -> (Client, Server, Client.ConnectionInfo) {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = try await MCPProtocol.makeServer(engine: engine)
        try await server.start(transport: wrap(serverTransport))
        let client = Client(name: "homeport-tests", version: "1.0.0",
                            configuration: Client.Configuration(protocolMode: .handshake))
        let info = try await client.connect(transport: clientTransport)
        return (client, server, info)
    }

    private func json<T: Encodable>(_ value: T) throws -> JSONObject {
        try MCPProtocol.jsonObject(value)
    }

    private func tool(_ name: String, handler: @escaping (JSONObject) throws -> Any) -> Homeport.Tool {
        Homeport.Tool(name: name, description: "Test", inputSchema: Schema.object([:]), handler: handler)
    }

    func testHandshakeOnlyAdvertisesTools() async throws {
        let (client, server, info) = try await connect()
        let capabilities = try json(info.capabilities)
        XCTAssertNotNil(capabilities["tools"])
        XCTAssertNil(capabilities["resources"])
        XCTAssertNil(capabilities["prompts"])
        XCTAssertTrue(MCP.Version.handshake.contains(info.protocolVersion), info.protocolVersion)
        XCTAssertEqual(info.serverInfo?.name, "homeport")
        XCTAssertEqual(info.serverInfo?.version, Homeport.Version.current)
        await client.disconnect()
        await server.stop()
    }

    func testToolsListIsTheRegistryWithItsSchemasAndAnnotations() async throws {
        let engine = MCPServer()
        let (client, server, _) = try await connect(engine)
        let listed = try json(try await client.listTools())
        let tools = try XCTUnwrap(listed["tools"] as? [JSONObject])
        XCTAssertEqual(tools.compactMap { $0.string("name") }, MCPServer.registeredToolNames)
        XCTAssertTrue(tools.allSatisfy { $0.object("annotations") != nil })
        // The schema arrives exactly as Homeport wrote it, unknown-argument guard included.
        let query = try XCTUnwrap(tools.first { $0.string("name") == "calendar_query" })
        XCTAssertEqual(query.object("inputSchema")?.bool("additionalProperties"), false)
        XCTAssertNotNil(query.object("inputSchema")?.object("properties")?["fields"])
        await client.disconnect()
        await server.stop()
    }

    func testResourceListsStillAnswerEmpty() async throws {
        let (client, server, _) = try await connect()
        let resources = try json(try await client.listResources())
        XCTAssertEqual((resources["resources"] as? [Any])?.count, 0)
        await client.disconnect()
        await server.stop()
    }

    func testAToolCallGoesThroughTheChokepoint() async throws {
        let (client, server, _) = try await connect()
        let result = try json(try await client.callTool(name: "bridge_ping"))
        XCTAssertNotEqual(result.bool("isError"), true)
        let text = try XCTUnwrap((result["content"] as? [JSONObject])?.first?.string("text"))
        XCTAssertTrue(text.contains("toolCount"), text)
        await client.disconnect()
        await server.stop()
    }

    func testUnknownToolIsStillAnInvalidParamsError() async throws {
        let (client, server, _) = try await connect()
        do {
            _ = try await client.callTool(name: "no_such_tool")
            XCTFail("an unknown tool must be refused")
        } catch let error as MCPError {
            XCTAssertEqual(error.code.rawValue, -32602)
        }
        await client.disconnect()
        await server.stop()
    }

    func testUnknownArgumentsAreStillRefused() async throws {
        let (client, server, _) = try await connect()
        let result = try json(try await client.callTool(name: "bridge_ping", arguments: ["nope": true]))
        XCTAssertEqual(result.bool("isError"), true)
        await client.disconnect()
        await server.stop()
    }

    /// A slow Notes call must not hold up a call on another lane: the SDK runs
    /// each request in its own task and the dispatcher keeps the lanes apart.
    func testASlowNotesCallDoesNotBlockAnotherLane() async throws {
        let entered = expectation(description: "Notes started")
        let release = DispatchSemaphore(value: 0)
        let engine = MCPServer(tools: [tool("notes_folders") { _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return ["folders": []]
        }, tool("calendar_query") { _ in ["events": []] }])
        let (client, server, _) = try await connect(engine)
        let notes = Task { try await client.callTool(name: "notes_folders") }
        await fulfillment(of: [entered], timeout: 2)
        let started = Date()
        let calendar = try json(try await client.callTool(name: "calendar_query"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertNotEqual(calendar.bool("isError"), true)
        release.signal()
        let finished = try json(try await notes.value)
        XCTAssertNotEqual(finished.bool("isError"), true)
        await client.disconnect()
        await server.stop()
    }

    func testProgressReachesTheClientBeforeTheResult() async throws {
        let (client, server, _) = try await connect()
        let seen = Seen()
        _ = await client.addNotificationHandler(for: ProgressNotification.self) { message in
            await seen.add(message.params.progress)
        }
        let result = try json(try await client.callTool(
            name: "bridge_batch",
            arguments: ["calls": [["tool": "bridge_ping"], ["tool": "bridge_ping"]]],
            meta: Metadata(progressToken: .random)))
        XCTAssertNotEqual(result.bool("isError"), true)
        var values = await seen.values
        for _ in 0..<40 where values.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
            values = await seen.values
        }
        XCTAssertEqual(values, [1, 2])
        await client.disconnect()
        await server.stop()
    }

    func testStringArgumentsAreReadAsTheirObject() throws {
        let msg: JSONObject = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                               "params": ["name": "bridge_ping", "arguments": "{\"warm\":true}"] as JSONObject]
        let fixed = try XCTUnwrap(MCPProtocol.normalized(msg))
        XCTAssertEqual(fixed.object("params")?.object("arguments")?.bool("warm"), true)
        XCTAssertNil(MCPProtocol.normalized(["method": "tools/call", "params": ["arguments": [:] as JSONObject] as JSONObject]))
        XCTAssertNil(MCPProtocol.normalized(["method": "tools/list"]))
        let raw = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"x","arguments":"{\"a\":1}"}}"#.utf8)
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: MCPProtocol.normalizing(raw)) as? JSONObject)
        XCTAssertEqual(parsed.object("params")?.object("arguments")?.int("a"), 1)
    }

    /// stdin closing right after the last request must not lose its reply.
    func testStdioSessionDrainsOnlyOnceEveryRequestIsAnswered() async throws {
        var session: StdioSession?
        let (client, server, _) = try await connect { transport in
            let wrapped = StdioSession(transport)
            session = wrapped
            return wrapped
        }
        let result = try json(try await client.callTool(name: "bridge_ping"))
        XCTAssertNotEqual(result.bool("isError"), true)
        await client.disconnect()
        let stdio = try XCTUnwrap(session)
        var drained = false
        for _ in 0..<100 where !drained {
            drained = await stdio.isDrained
            if !drained { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertTrue(drained)
        await stdio.drained()   // returns at once now
        await server.stop()
    }

    // MARK: - Streamable HTTP

    private let identity = ["tailscale-user-login": "you@github", "x-forwarded-for": "100.64.0.10",
                            "content-type": "application/json"]

    /// What `pipeline/selftest.sh` sends: no Accept header, no initialize first.
    func testHTTPAnswersAPlainJSONToolCall() async throws {
        let endpoint = HTTPEndpoint(engine: MCPServer())
        let body = Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"bridge_ping","arguments":{}}}"#.utf8)
        let reply = await MCPProtocol.serveHTTP(endpoint, path: "/mcp", headers: identity, body: body)
        XCTAssertEqual(reply.status, 200, String(decoding: reply.body, as: UTF8.self))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: reply.body) as? JSONObject)
        XCTAssertEqual(json.int("id"), 7)
        XCTAssertNotEqual(json.object("result")?.bool("isError"), true)
        XCTAssertNil(reply.headers.first { $0.key.lowercased() == "mcp-session-id" }, "stateless, as before")
    }

    func testHTTPInitializeAndANotification() async throws {
        let endpoint = HTTPEndpoint(engine: MCPServer())
        let initialize = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#.utf8)
        let reply = await MCPProtocol.serveHTTP(endpoint, path: "/mcp", headers: identity, body: initialize)
        XCTAssertEqual(reply.status, 200, String(decoding: reply.body, as: UTF8.self))
        let result = try XCTUnwrap((try JSONSerialization.jsonObject(with: reply.body) as? JSONObject)?.object("result"))
        XCTAssertEqual(result.string("protocolVersion"), "2025-06-18")
        let note = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        let accepted = await MCPProtocol.serveHTTP(endpoint, path: "/mcp", headers: identity, body: note)
        XCTAssertEqual(accepted.status, 202)
    }

    func testHTTPToolCallWithoutIdentityIsRefused() async throws {
        let endpoint = HTTPEndpoint(engine: MCPServer())
        let body = Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"bridge_ping","arguments":{}}}"#.utf8)
        let reply = await MCPProtocol.serveHTTP(endpoint, path: "/mcp", headers: ["content-type": "application/json"], body: body)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: reply.body) as? JSONObject)
        XCTAssertEqual(json.object("error")?.int("code"), -32600)
        XCTAssertNil(json["result"])
    }

    // MARK: - Apple Docs on the SDK path

    func testAppleDocsToolsAreListedReadOnlyThroughTheSDK() async throws {
        let (client, server, _) = try await connect()
        let listed = try json(try await client.listTools())
        let tools = try XCTUnwrap(listed["tools"] as? [JSONObject])
        for name in ["appledocs_search", "appledocs_get"] {
            let tool = try XCTUnwrap(tools.first { $0.string("name") == name }, name)
            XCTAssertEqual(tool.object("annotations")?.bool("readOnlyHint"), true, name)
            XCTAssertEqual(tool.object("annotations")?.bool("openWorldHint"), true, name)
            XCTAssertNil(tool.object("inputSchema")?.object("properties")?["idempotencyKey"], name)
        }
        let search = try XCTUnwrap(tools.first { $0.string("name") == "appledocs_search" })
        XCTAssertNotNil(search.object("inputSchema")?.object("properties")?["fields"])
        await client.disconnect()
        await server.stop()
    }

    /// The HTTP path end to end: Homeport's scope check, then the SDK, then the
    /// chokepoint. The call carries an unknown argument, so it stops at the
    /// chokepoint's argument check before any network request.
    func testAppleDocsOverHTTPKeepTheirScopeCheckAndReachTheChokepoint() async throws {
        let caller = TailnetIdentity.Caller(address: "100.64.0.10", userLogin: "you@github")
        func policy(_ scopes: [String]) -> Auth.Policy {
            Auth.parsePolicy(["allowedUsers": ["you@github"],
                              "nodes": ["laptop": ["address": "100.64.0.10", "scopes": scopes]]])
        }
        let call: JSONObject = ["jsonrpc": "2.0", "id": 9, "method": "tools/call",
                                "params": ["name": "appledocs_search",
                                           "arguments": "{\"query\":\"Array\",\"nope\":1}"] as JSONObject]
        // An unenrolled node and a node with no scopes are refused before the SDK sees anything.
        let stranger = TailnetIdentity.Caller(address: "100.64.0.99", userLogin: "you@github")
        XCTAssertThrowsError(try HTTPTransport.gate(call, as: stranger, policy: policy(["read"]))) {
            XCTAssertTrue($0 is Auth.Denial)
        }
        XCTAssertThrowsError(try HTTPTransport.gate(call, as: caller, policy: policy([]))) {
            XCTAssertTrue($0 is Auth.Denial)
        }
        // A read-only node may call it, and the string arguments were read as their object first.
        let msg = try HTTPTransport.gate(call, as: caller, policy: policy(["read"]))
        XCTAssertEqual(msg.object("params")?.object("arguments")?.string("query"), "Array")

        let endpoint = HTTPEndpoint(engine: MCPServer())
        let reply = await MCPProtocol.serveHTTP(endpoint, path: "/mcp", headers: identity,
                                                body: try JSONSerialization.data(withJSONObject: msg))
        XCTAssertEqual(reply.status, 200, String(decoding: reply.body, as: UTF8.self))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: reply.body) as? JSONObject)
        XCTAssertEqual(json.int("id"), 9)
        let result = try XCTUnwrap(json.object("result"))
        XCTAssertEqual(result.bool("isError"), true)
        let text = (result["content"] as? [JSONObject])?.first?.string("text") ?? ""
        XCTAssertTrue(text.contains("Unknown argument") && text.contains("nope"), text)
    }
}

private actor Seen {
    private(set) var values: [Double] = []
    func add(_ value: Double) { values.append(value) }
}
