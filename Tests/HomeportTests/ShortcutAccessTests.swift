import CryptoKit
import Darwin
import XCTest
@testable import Homeport

private let fixtureToken = "synthetic-shortcut-test-credential"

func withShortcutTestAccess(node: String?, names: Set<String>, _ work: () throws -> Void) throws {
    let saved = ShortcutAccess.config, savedPolicy = ShortcutAccess.policy
    let hash = SHA256.hash(data: Data(fixtureToken.utf8)).map { String(format: "%02x", $0) }.joined()
    ShortcutAccess.config = {
        try ShortcutAccess.parse([
            "version": 1,
            "callers": ["controller": ["node": node ?? "stdio", "tokenSha256": hash]],
            "shortcuts": names.map { ["name": $0, "callers": ["controller"]] }
        ])
    }
    ShortcutAccess.policy = {
        Auth.parsePolicy(["nodes": [node ?? "local": ["address": "100.100.100.100", "scopes": ["read", "run"]]]])
    }
    defer { ShortcutAccess.config = saved; ShortcutAccess.policy = savedPolicy }
    try ShortcutAccess.with(.init(node: node, authorization: "Bearer \(fixtureToken)"), work)
}

final class ShortcutAccessTests: XCTestCase {
    private func call(_ server: MCPServer, _ name: String, _ args: JSONObject,
                      context: ShortcutAccess.Context? = nil) throws -> JSONObject {
        let done = expectation(description: "reply")
        var reply: JSONObject?
        server.dispatch(["id": 1, "method": "tools/call", "params": ["name": name, "arguments": args]],
                        caller: (context ?? ShortcutAccess.current)?.node, shortcutContext: context) { out in
            reply = out?.object("result"); done.fulfill()
        }
        wait(for: [done], timeout: 5)
        return try XCTUnwrap(reply)
    }

    private func payload(_ result: JSONObject) throws -> JSONObject {
        let text = (result["content"] as? [JSONObject])?.first?.string("text") ?? ""
        return try XCTUnwrap(testPayload(text))
    }

    func testRightCredentialNodeNameAndConfirmationReachExecution() throws {
        try withShortcutTestAccess(node: "example-node", names: ["Allowed"]) {
            let real = try XCTUnwrap(ShortcutsTools.all.first { $0.name == "shortcuts_run" })
            var executions = 0
            let server = MCPServer(tools: [Tool(name: real.name, description: real.description,
                inputSchema: real.inputSchema, handler: { args in
                    try ShortcutAccess.authorize(args.string("name") ?? "")
                    XCTAssertEqual(args.bool("confirm"), true)
                    executions += 1
                    return ["ok": true]
                })])
            let args: JSONObject = ["name": "Allowed", "confirm": true, "idempotencyKey": UUID().uuidString]
            let result = try call(server, "shortcuts_run", args)
            XCTAssertEqual(result.bool("isError"), false)
            XCTAssertEqual(executions, 1)
            XCTAssertEqual(try payload(call(server, "shortcuts_run", args)).bool("replayed"), true)
            XCTAssertEqual(executions, 1)
            let noToken = ShortcutAccess.Context(node: "example-node")
            let refused = try call(server, "shortcuts_run", args, context: noToken)
            XCTAssertEqual(refused.bool("isError"), true, "replay must reauthorize")
            ShortcutAccess.config = { try ShortcutAccess.parse(["version": 1, "callers": [:], "shortcuts": []]) }
            XCTAssertEqual(try call(server, "shortcuts_run", args).bool("isError"), true)
        }
    }

    func testRefusesMissingWrongTokenNodeNameAndCallerGrant() throws {
        try withShortcutTestAccess(node: "example-node", names: ["Allowed"]) {
            let policy = ShortcutAccess.policy()
            ShortcutAccess.policy = {
                Auth.parsePolicy(["nodes": [
                    "example-node": ["address": "100.100.100.100", "scopes": ["run"]],
                    "other-node": ["address": "100.100.100.101", "scopes": ["run"]]
                ]])
            }
            for context in [ShortcutAccess.Context(node: "example-node"),
                            .init(node: "example-node", authorization: "Bearer wrong-test-token"),
                            .init(node: "other-node", authorization: "Bearer \(fixtureToken)"),
                            .init(node: nil, authorization: "Bearer \(fixtureToken)")] {
                try ShortcutAccess.with(context) { XCTAssertThrowsError(try ShortcutAccess.authorize("Allowed")) }
            }
            for name in ["Unknown", "allowed", "Allowed (id)"] {
                XCTAssertThrowsError(try ShortcutAccess.authorize(name))
            }
            ShortcutAccess.policy = { policy }
            XCTAssertNoThrow(try ShortcutAccess.authorize(" Allowed "))
            let config = try ShortcutAccess.config()
            ShortcutAccess.config = { .init(callers: config.callers, shortcuts: ["Allowed": ["someone-else"]]) }
            XCTAssertThrowsError(try ShortcutAccess.authorize("Allowed"))
        }
    }

    func testRunScopeIsRequiredForDiscoveryAndExecution() throws {
        try withShortcutTestAccess(node: "example-node", names: ["Allowed"]) {
            ShortcutAccess.policy = { Auth.parsePolicy(["nodes": ["example-node": ["address": "100.100.100.100", "scopes": ["read", "write"]]]]) }
            XCTAssertThrowsError(try ShortcutAccess.authorize("Allowed"))
            XCTAssertTrue(ShortcutAccess.discovery().isEmpty)
        }
    }

    func testDiscoveryOnlyMarksThisCallersGrantsAndNeverShowsCredentials() throws {
        try withShortcutTestAccess(node: "example-node", names: ["Allowed"]) {
            let rows = try XCTUnwrap(ShortcutsTools.listing("Allowed (123)\nOther (456)\n", folders: false)["shortcuts"] as? [JSONObject])
            XCTAssertEqual(rows.map { $0.bool("runnable") }, [true, false])
            let ping = try payload(call(MCPServer(), "bridge_ping", [:]))
            let entries = try XCTUnwrap(ping["shortcuts"] as? [JSONObject])
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.string("name"), "Allowed")
            XCTAssertEqual(entries.first?.bool("runnable"), true)
            let context = ShortcutAccess.Context(node: "example-node")
            ShortcutAccess.with(context) {
                XCTAssertTrue(ShortcutAccess.discovery().isEmpty)
                let hidden = ShortcutsTools.listing("Allowed (123)\n", folders: false)["shortcuts"] as? [JSONObject]
                XCTAssertEqual(hidden?.first?.bool("runnable"), false)
            }
            let text = JSON.text(ping)
            XCTAssertFalse(text.contains(fixtureToken))
            XCTAssertFalse(text.contains("tokenSha256"))
            XCTAssertFalse(text.contains("controller"))
        }
    }

    func testMissingAndInvalidFileRefuseHTTPAndStdioWithSetupGuidance() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("shortcuts.json")
        try withShortcutTestAccess(node: "example-node", names: ["Allowed"]) {
            ShortcutAccess.config = { try ShortcutAccess.load(file) }
            let real = try XCTUnwrap(ShortcutsTools.all.first { $0.name == "shortcuts_run" })
            var executions = 0
            let server = MCPServer(tools: [Tool(name: real.name, description: real.description,
                inputSchema: real.inputSchema, handler: { _ in executions += 1; return ["ok": true] })])
            for contents: String? in [nil, "invalid", "{}", ""] {
                if let contents { try Data(contents.utf8).write(to: file) }
                XCTAssertThrowsError(try ShortcutAccess.load(file))
                for node: String? in ["example-node", nil] {
                    let response = try call(server, "shortcuts_run", ["name": "Allowed", "confirm": true],
                                            context: .init(node: node, authorization: "Bearer \(fixtureToken)"))
                    XCTAssertEqual(response.bool("isError"), true)
                    let text = JSON.text(response)
                    for guidance in ["nothing ran", "~/Library/Application Support/homeport/shortcuts.json",
                                     "examples/shortcuts.example.json", "pipeline/shortcuts-caller.sh"] {
                        XCTAssertTrue(text.contains(guidance), text)
                    }
                    XCTAssertFalse(text.contains(fixtureToken))
                }
            }
            try Data("{\"version\":1,\"callers\":{},\"shortcuts\":[]}".utf8).write(to: file)
            XCTAssertThrowsError(try ShortcutAccess.authorize("Allowed"))
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: dir.appendingPathComponent("missing").path)
            XCTAssertThrowsError(try ShortcutAccess.authorize("Allowed"))
            XCTAssertEqual(executions, 0)
        }
    }

    func testLegacyPolicyWithoutFileRefusesHTTPAndStdioWithNamesOnlyMigrationHint() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try withShortcutTestAccess(node: "example-node", names: ["Allowed"]) {
            ShortcutAccess.config = { try ShortcutAccess.load(file) }
            for names: [String] in [["Legacy", "Other\nShortcut"], []] {
                ShortcutAccess.policy = {
                    Auth.parsePolicy(["allowedShortcuts": names,
                        "localModel": ["headerValue": "synthetic-private-policy-token"],
                        "nodes": ["example-node": ["address": "100.100.100.100", "scopes": ["run"]]]])
                }
                for node: String? in ["example-node", nil] {
                    try ShortcutAccess.with(.init(node: node, authorization: "Bearer \(fixtureToken)")) {
                        XCTAssertThrowsError(try ShortcutAccess.authorize("Legacy")) { error in
                            let message = (error as? ToolError)?.message ?? ""
                            let lines = message.components(separatedBy: "\n")
                            XCTAssertEqual(lines.count, 2, "migration hint must stay on one line")
                            XCTAssertEqual(lines.last, "Migration: policy.json allowedShortcuts no longer authorizes runs; move these names to shortcuts.json: \(String(decoding: JSON.line(names.sorted()), as: UTF8.self))")
                            XCTAssertFalse(message.contains(fixtureToken))
                            XCTAssertFalse(message.contains("synthetic-private-policy-token"))
                        }
                    }
                }
            }
        }
    }

    func testFileReloadUsesCallerGrantsDespiteLegacyPolicy() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try withShortcutTestAccess(node: "example-node", names: ["Allowed"]) {
            let caller = try XCTUnwrap(ShortcutAccess.config().callers["controller"])
            ShortcutAccess.policy = {
                Auth.parsePolicy(["allowedShortcuts": ["Legacy"],
                    "nodes": ["example-node": ["address": "100.100.100.100", "scopes": ["run"]]]])
            }
            let root: JSONObject = ["version": 1,
                "callers": ["controller": ["node": caller.node,
                    "tokenSha256": caller.digest.map { String(format: "%02x", $0) }.joined()]],
                "shortcuts": [["name": "Allowed", "callers": ["controller"]]]]
            try Data(JSON.text(root).utf8).write(to: file)
            ShortcutAccess.config = { try ShortcutAccess.load(file) }
            XCTAssertNoThrow(try ShortcutAccess.authorize("Allowed"))
            XCTAssertThrowsError(try ShortcutAccess.authorize("Legacy"))
            try Data("invalid".utf8).write(to: file)
            XCTAssertThrowsError(try ShortcutAccess.authorize("Allowed"))
            try FileManager.default.removeItem(at: file)
            XCTAssertThrowsError(try ShortcutAccess.authorize("Allowed"))
        }
    }

    func testMalformedConfigAndConstantTimeComparison() throws {
        for root: JSONObject in [[:], ["version": true, "callers": [:], "shortcuts": []],
                                ["version": 2, "callers": [:], "shortcuts": []],
                                ["version": 1, "callers": [:], "shortcuts": [["name": "A", "callers": ["unknown"]]]],
                                ["version": 1, "callers": [:], "shortcuts": [["name": "A", "callers": [123]]]] ] {
            XCTAssertThrowsError(try ShortcutAccess.parse(root))
        }
        let zeros = [UInt8](repeating: 0, count: 32)
        XCTAssertTrue(ShortcutAccess.constantTimeEqual(zeros, zeros))
        for index in 0..<32 {
            var changed = zeros; changed[index] = 1
            XCTAssertFalse(ShortcutAccess.constantTimeEqual(zeros, changed))
        }
        XCTAssertFalse(ShortcutAccess.constantTimeEqual([], zeros))
    }

    func testStdioRequiresItsOwnTokenAndExplicitStdioGrant() throws {
        try withShortcutTestAccess(node: nil, names: ["Allowed"]) {
            XCTAssertNoThrow(try ShortcutAccess.authorize("Allowed"))
            try ShortcutAccess.with(.init(node: nil)) { XCTAssertThrowsError(try ShortcutAccess.authorize("Allowed")) }
        }
    }

    func testCredentialsStayOutOfErrorsLogsAuditAndDiagnostics() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let log = try FileHandle(forWritingTo: file)
        let original = dup(STDERR_FILENO)
        defer {
            dup2(original, STDERR_FILENO); close(original)
            try? log.close()
            try? FileManager.default.removeItem(at: file)
        }
        dup2(log.fileDescriptor, STDERR_FILENO)
        try withShortcutTestAccess(node: "example-node", names: ["Allowed"]) {
            let server = MCPServer()
            let response = try call(server, "shortcuts_run", ["name": "Allowed"],
                                    context: .init(node: "example-node", authorization: "Bearer \(fixtureToken)-wrong"))
            let hash = ShortcutAccess.current?.partition ?? ""
            let text = JSON.text(response)
            XCTAssertFalse(text.contains(fixtureToken))
            XCTAssertFalse(text.contains(hash))
            AuditLog.record(tool: "shortcuts_run", caller: "example-node", transport: "http",
                            outcome: "error", ms: 0, to: file)
            let logged = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(logged.contains(fixtureToken))
            XCTAssertFalse(logged.contains(hash))
        }
    }

    func testNestedJobsCarryCredentialsAndKeepOutputPrivate() throws {
        try withShortcutTestAccess(node: "example-node", names: ["Allowed"]) {
            let server = MCPServer()
            let batch = try payload(call(server, "bridge_batch", ["calls": [
                ["tool": "shortcuts_run", "arguments": ["name": "Allowed"]],
                ["tool": "shortcuts_run", "arguments": ["name": "Denied", "confirm": true]]
            ]]))
            let text = JSON.text(batch)
            XCTAssertTrue(text.contains("confirm:true"), "nested call must reach the confirmation gate")
            XCTAssertFalse(text.contains(fixtureToken))
            let started = try payload(call(server, "bridge_job", ["action": "start", "tool": "shortcuts_run", "arguments": ["name": "Allowed"]]))
            let id = try XCTUnwrap(started.string("jobId"))
            let completed = try payload(call(server, "bridge_job", ["action": "result", "jobId": id, "waitSeconds": 2]))
            XCTAssertTrue(completed.string("result")?.contains("confirm:true") == true)
            XCTAssertFalse(JSON.text(completed).contains(fixtureToken))
            XCTAssertFalse(JSON.text(completed).contains("credential:"))
            let hidden = try call(server, "bridge_job", ["action": "result", "jobId": id],
                                  context: .init(node: "example-node", authorization: "Bearer other-test-token"))
            XCTAssertEqual(hidden.bool("isError"), true)
        }
    }
}
