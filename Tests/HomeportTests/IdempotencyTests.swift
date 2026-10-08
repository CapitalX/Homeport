import XCTest
@testable import Homeport

/// A replayed result must only ever go back to the caller that made the call,
/// and only for exactly that call.
final class IdempotencyTests: XCTestCase {

    /// Keys are unique per test so the shared in-memory cache can't leak
    /// between cases.
    private func key() -> String { "test-\(UUID().uuidString)" }

    private func isHit(_ lookup: Idempotency.Lookup) -> Any? {
        if case .hit(let value) = lookup { return value }
        return nil
    }

    private func isConflict(_ lookup: Idempotency.Lookup) -> Bool {
        if case .conflict = lookup { return true }
        return false
    }

    private func isMiss(_ lookup: Idempotency.Lookup) -> Bool {
        if case .miss = lookup { return true }
        return false
    }

    func testSameCallerSameCallReplays() {
        let k = key()
        let args: JSONObject = ["title": "Milk", "list": "Groceries"]
        Idempotency.record(key: k, tool: "reminders_create", caller: "laptop", args: args, result: ["id": "1"])
        let hit = isHit(Idempotency.replay(key: k, tool: "reminders_create", caller: "laptop", args: args))
        XCTAssertEqual((hit as? JSONObject)?.string("id"), "1")
    }

    func testAnotherCallerNeverSeesTheResult() {
        let k = key()
        let args: JSONObject = ["id": "memo-1"]
        Idempotency.record(key: k, tool: "voicememos_summarize", caller: "laptop", args: args,
                           result: ["summary": "private"])
        XCTAssertTrue(isMiss(Idempotency.replay(key: k, tool: "voicememos_summarize", caller: "phone", args: args)))
        XCTAssertTrue(isMiss(Idempotency.replay(key: k, tool: "voicememos_summarize", caller: nil, args: args)),
                      "stdio is its own caller")
    }

    /// A node can't be named so its slot collides with stdio's.
    func testNodeNamedStdioIsNotStdio() {
        let k = key()
        Idempotency.record(key: k, tool: "notes_create", caller: nil, args: [:], result: ["ok": true])
        XCTAssertTrue(isMiss(Idempotency.replay(key: k, tool: "notes_create", caller: "stdio", args: [:])))
    }

    func testSameKeyDifferentArgumentsIsAConflict() {
        let k = key()
        Idempotency.record(key: k, tool: "reminders_create", caller: "laptop",
                           args: ["title": "Milk"], result: ["id": "1"])
        XCTAssertTrue(isConflict(Idempotency.replay(key: k, tool: "reminders_create", caller: "laptop",
                                                    args: ["title": "Eggs"])))
    }

    func testSameKeyDifferentToolIsAConflict() {
        let k = key()
        Idempotency.record(key: k, tool: "reminders_create", caller: "laptop", args: [:], result: ["id": "1"])
        XCTAssertTrue(isConflict(Idempotency.replay(key: k, tool: "notes_create", caller: "laptop", args: [:])))
    }

    func testFingerprintIgnoresKeyOrderButNotValues() {
        let a: JSONObject = ["title": "Milk", "list": "Groceries", "due": ["day": 1, "month": 2]]
        let b: JSONObject = ["due": ["month": 2, "day": 1], "list": "Groceries", "title": "Milk"]
        XCTAssertEqual(Idempotency.fingerprint(a), Idempotency.fingerprint(b))
        XCTAssertNotEqual(Idempotency.fingerprint(a), Idempotency.fingerprint(["title": "Milk"]))
    }

    /// End to end through the server: the second caller's call runs (or fails)
    /// on its own, and a changed-argument retry is refused with an error.
    func testServerRefusesReusedKeyWithOtherArguments() throws {
        let server = MCPServer()
        let k = key()
        // Seeded directly, so neither call reaches Reminders: the first is
        // refused before the handler, the second is served from the cache.
        Idempotency.record(key: k, tool: "reminders_create", caller: "laptop",
                           args: ["title": "Milk"], result: ["id": "1"])
        let reply = try call(server, caller: "laptop",
                             ["name": "reminders_create",
                              "arguments": ["title": "Eggs", "idempotencyKey": k] as JSONObject])
        XCTAssertTrue(reply.contains("already used for a different call"), reply)

        let replay = try call(server, caller: "laptop",
                              ["name": "reminders_create",
                               "arguments": ["title": "Milk", "idempotencyKey": k] as JSONObject])
        XCTAssertTrue(replay.contains("replayed"), replay)
    }

    private func call(_ server: MCPServer, caller: String?, _ params: JSONObject) throws -> String {
        var out: String?
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params],
                      caller: caller) { response in
            out = String(describing: response)
        }
        return try XCTUnwrap(out)
    }
}
