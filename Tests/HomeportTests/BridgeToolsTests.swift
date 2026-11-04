import XCTest
@testable import Homeport

/// `bridge_batch` and `bridge_job` run OTHER tools, so what matters is that a
/// nested call is exactly a direct call: same checks, same guards, same scope
/// cost over the tailnet, and no way to reach a result from another caller.
/// Pure: the nested calls here are refused before any framework is touched,
/// or are `bridge_ping`, which needs no grant.
final class BridgeToolsTests: XCTestCase {

    private func call(_ server: MCPServer, caller: String?, _ name: String, _ args: JSONObject) throws -> JSONObject {
        var out: JSONObject?
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                       "params": ["name": name, "arguments": args] as JSONObject],
                      caller: caller) { out = $0 }
        return try XCTUnwrap(try XCTUnwrap(out).object("result"), "no result")
    }

    /// The tool text, with the untrusted fence stripped back to its JSON.
    private func payload(_ result: JSONObject) throws -> JSONObject {
        let text = (result["content"] as? [JSONObject])?.first?.string("text") ?? ""
        return try XCTUnwrap(testPayload(text), text)
    }

    private func text(_ result: JSONObject) -> String {
        (result["content"] as? [JSONObject])?.first?.string("text") ?? ""
    }

    /// A call refused by the argument check, before any framework access.
    private let refused: JSONObject = ["tool": "reminders_query", "arguments": ["bogus": 1] as JSONObject]
    private let ping: JSONObject = ["tool": "bridge_ping"]

    // MARK: - bridge_batch

    func testBatchRunsEveryCallAndReportsEachOutcome() throws {
        let server = MCPServer()
        let result = try call(server, caller: nil, "bridge_batch", ["calls": [ping, refused]])
        XCTAssertEqual(result.bool("isError"), false)
        let out = try payload(result)
        XCTAssertEqual(out.int("count"), 2)
        XCTAssertEqual(out.int("succeeded"), 1)
        XCTAssertEqual(out.int("failed"), 1)
        let results = try XCTUnwrap(out["results"] as? [JSONObject])
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].bool("isError"), false)
        XCTAssertTrue(results[0].string("result")?.contains("toolCount") == true, "\(results[0])")
        XCTAssertEqual(results[1].bool("isError"), true)
        XCTAssertTrue(results[1].string("result")?.contains("Unknown argument") == true, "\(results[1])")
        XCTAssertNil(out["skipped"], "every call ran")
    }

    func testBatchStopsAtTheFirstFailureWhenAsked() throws {
        let server = MCPServer()
        let out = try payload(try call(server, caller: nil, "bridge_batch",
                                       ["calls": [refused, ping], "stopOnError": true]))
        XCTAssertEqual(out.int("failed"), 1)
        XCTAssertEqual(out.int("skipped"), 1)
        XCTAssertEqual(out.int("succeeded"), 0)
        let results = try XCTUnwrap(out["results"] as? [JSONObject])
        XCTAssertEqual(results[1].bool("skipped"), true)
        XCTAssertNil(results[1]["result"], "a skipped call never ran")
    }

    func testBatchIsCheckedWholeBeforeAnythingRuns() throws {
        let server = MCPServer()
        func complaint(_ calls: Any) throws -> String {
            let result = try call(server, caller: nil, "bridge_batch", ["calls": calls])
            XCTAssertEqual(result.bool("isError"), true)
            return text(result)
        }
        XCTAssertTrue(try complaint([ping, ["tool": "bridge_batch"]]).contains("calls[1]: bridge_batch cannot run"))
        XCTAssertTrue(try complaint([["tool": "bridge_job", "arguments": ["action": "list"]]]).contains("cannot run inside"))
        XCTAssertTrue(try complaint([["tool": "no_such_tool"]]).contains("calls[0]: unknown tool"))
        XCTAssertTrue(try complaint([["tool": "bridge_ping", "extra": 1]]).contains("unknown field"))
        XCTAssertTrue(try complaint([["tool": "bridge_ping", "arguments": "x"]]).contains("must be an object"))
        XCTAssertTrue(try complaint(["not an object"]).contains("calls[0] must be an object"))
        XCTAssertTrue(try complaint([Any]()).contains("non-empty"))
        XCTAssertTrue(try complaint(Array(repeating: ping, count: BridgeTools.maxBatchCalls + 1)).contains("at most"))
    }

    func testRestoredShortcutsUseTheNestedChokepoint() throws {
        try withShortcutTestAccess(node: "laptop", names: ["Allowed"]) {
            let server = MCPServer()
            let requests: [JSONObject] = [
                ["tool": "shortcuts_run", "arguments": ["name": "Allowed"]],
                ["tool": "shortcuts_run", "arguments": ["name": "Denied", "confirm": true]],
                ["tool": "shortcuts_build", "arguments": ["name": "Empty", "actions": []]],
                ["tool": "shortcuts_fetch", "arguments": ["link": "bad"]],
                ["tool": "shortcuts_list", "arguments": ["bogus": true]]
            ]
            let batch = try payload(try call(server, caller: "laptop", "bridge_batch", ["calls": requests]))
            XCTAssertEqual(batch.int("failed"), requests.count)
            let results = try XCTUnwrap(batch["results"] as? [JSONObject])
            XCTAssertTrue(results[0].string("result")?.contains("confirm:true") == true)
            XCTAssertTrue(results[1].string("result")?.contains("nothing ran") == true)
            XCTAssertTrue(results[4].string("result")?.contains("Unknown argument") == true)

            let started = try payload(try call(server, caller: "laptop", "bridge_job",
                ["action": "start", "tool": "shortcuts_run", "arguments": ["name": "Allowed"]]))
            let id = try XCTUnwrap(started.string("jobId"))
            try waitForJob(id)
            let completed = try payload(try call(server, caller: "laptop", "bridge_job", ["action": "result", "jobId": id]))
            XCTAssertEqual(completed.bool("isError"), true)
            XCTAssertTrue(completed.string("result")?.contains("confirm:true") == true)
        }
    }

    // MARK: - bridge_job

    func testJobWaitWakesEveryWaiterPromptlyForEveryTerminalState() throws {
        let cases: [(JobStore.State, Bool)] = [(.done, false), (.failed, false),
                                              (.cancelled, false), (.cancelled, true)]
        for (state, queuedCancel) in cases {
            let store = JobStore()
            let (job, _) = try store.create(tool: "bridge_ping", owner: "stdio")
            if !queuedCancel { XCTAssertTrue(store.markRunning(job.id)) }
            let returned = expectation(description: "waiters returned for \(state)")
            returned.expectedFulfillmentCount = 2
            for _ in 0..<2 {
                DispatchQueue.global().async {
                    do {
                        let finished = try store.wait(job.id, owner: "stdio", seconds: 2)
                        XCTAssertEqual(finished.state, state)
                        let ended = try XCTUnwrap(finished.finished)
                        XCTAssertLessThan(Date().timeIntervalSince(ended), 0.05)
                    } catch {
                        XCTFail("\(error)")
                    }
                    returned.fulfill()
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                if state == .cancelled {
                    _ = try? store.cancel(job.id, owner: "stdio")
                    if queuedCancel { return }
                }
                store.finish(job.id, text: state == .cancelled ? "CANCELLED: stopped" : "{}",
                             isError: state != .done)
            }
            wait(for: [returned], timeout: 3)
        }
    }

    func testJobWaitTimeoutReturnsTheUnfinishedJob() throws {
        let store = JobStore()
        let (job, _) = try store.create(tool: "bridge_ping", owner: "stdio")
        XCTAssertTrue(store.markRunning(job.id))
        let (other, _) = try store.create(tool: "bridge_ping", owner: "stdio")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            store.finish(other.id, text: "{}", isError: false)
        }
        for seconds in [-1, 0, 1] {
            let started = Date()
            let pending = try store.wait(job.id, owner: "stdio", seconds: seconds)
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertEqual(pending.state, .running)
            XCTAssertNil(pending.finished)
            XCTAssertGreaterThanOrEqual(elapsed, TimeInterval(max(0, seconds)))
            XCTAssertLessThan(elapsed, TimeInterval(max(0, seconds)) + 0.5)
        }
        XCTAssertThrowsError(try store.wait(job.id, owner: "http:other", seconds: 1))
        XCTAssertThrowsError(try store.wait("missing", owner: "stdio", seconds: 1))
    }

    private func waitForJob(_ id: String) throws {
        let finished = expectation(description: "job completed")
        let owner = BridgeTools.owner("laptop")
        DispatchQueue.global().async {
            let end = Date().addingTimeInterval(2)
            while Date() < end {
                if (try? JobStore.shared.get(id, owner: owner))?.state.isFinished == true {
                    finished.fulfill()
                    return
                }
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        wait(for: [finished], timeout: 3)
    }

    func testJobRunsInTurnAndItsResultIsReadableByItsOwnerOnly() throws {
        let server = MCPServer()
        let started = try payload(try call(server, caller: "laptop", "bridge_job",
                                           ["action": "start", "tool": "bridge_ping"]))
        let id = try XCTUnwrap(started.string("jobId"))
        XCTAssertEqual(started.string("state"), "queued")
        try waitForJob(id)

        let status = try payload(try call(server, caller: "laptop", "bridge_job", ["action": "status", "jobId": id]))
        XCTAssertEqual(status.string("state"), "done")
        XCTAssertNil(status["result"], "status never carries the result")

        let result = try payload(try call(server, caller: "laptop", "bridge_job", ["action": "result", "jobId": id]))
        XCTAssertEqual(result.bool("isError"), false)
        XCTAssertTrue(result.string("result")?.contains("toolCount") == true, "\(result)")

        // Another node, and stdio, asking for the same id get nothing.
        for other in ["phone", nil] {
            let denied = try call(server, caller: other, "bridge_job", ["action": "result", "jobId": id])
            XCTAssertEqual(denied.bool("isError"), true, other ?? "stdio")
            XCTAssertTrue(text(denied).contains("No job"), text(denied))
        }
        let listed = try payload(try call(server, caller: "laptop", "bridge_job", ["action": "list"]))
        XCTAssertTrue((listed["jobs"] as? [JSONObject])?.contains { $0.string("jobId") == id } == true)

        let late = try call(server, caller: "laptop", "bridge_job", ["action": "cancel", "jobId": id])
        XCTAssertTrue(text(late).contains("already finished"), text(late))
    }

    func testAFailedJobReportsTheToolsErrorText() throws {
        let server = MCPServer()
        let started = try payload(try call(server, caller: "laptop", "bridge_job",
                                           ["action": "start", "tool": "reminders_query",
                                            "arguments": ["bogus": 1] as JSONObject]))
        let id = try XCTUnwrap(started.string("jobId"))
        try waitForJob(id)
        let result = try payload(try call(server, caller: "laptop", "bridge_job", ["action": "result", "jobId": id]))
        XCTAssertEqual(result.string("state"), "failed")
        XCTAssertEqual(result.bool("isError"), true)
        XCTAssertTrue(result.string("result")?.contains("Unknown argument") == true, "\(result)")
    }

    func testACancelledJobNeverRuns() throws {
        let server = MCPServer()
        // Hold the queue so the job stays queued until we have cancelled it.
        let gate = DispatchSemaphore(value: 0)
        BridgeQueue.reminders.async { gate.wait() }
        defer { gate.signal() }

        let started = try payload(try call(server, caller: "laptop", "bridge_job",
                                           ["action": "start", "tool": "reminders_query", "arguments": ["bogus": 1] as JSONObject]))
        let id = try XCTUnwrap(started.string("jobId"))
        let before = try payload(try call(server, caller: "laptop", "bridge_job", ["action": "result", "jobId": id]))
        XCTAssertEqual(before.string("state"), "queued")
        XCTAssertTrue(before.string("note")?.contains("Not finished") == true)

        let cancelled = try payload(try call(server, caller: "laptop", "bridge_job", ["action": "cancel", "jobId": id]))
        XCTAssertEqual(cancelled.string("state"), "cancelled")
        gate.signal()
        try waitForJob(id)
        let after = try payload(try call(server, caller: "laptop", "bridge_job", ["action": "status", "jobId": id]))
        XCTAssertEqual(after.string("state"), "cancelled")
        XCTAssertNil(after["startedAt"], "a cancelled job must not have run")
    }

    func testJobRefusesWhatCannotBeQueued() throws {
        let server = MCPServer()
        let cases: [(JSONObject, String)] = [
            (["action": "start", "tool": "bridge_job"], "cannot start another job"),
            (["action": "start", "tool": "no_such_tool"], "Unknown tool"),
            (["action": "start"], "`tool` is required"),
            (["action": "start", "tool": "bridge_ping", "arguments": "x"], "must be an object"),
            (["action": "status"], "`jobId` is required"),
            (["action": "purge"], "must be one of"),
        ]
        for (args, expected) in cases {
            let result = try call(server, caller: "laptop", "bridge_job", args)
            XCTAssertEqual(result.bool("isError"), true, expected)
            XCTAssertTrue(text(result).contains(expected), text(result))
        }
    }

    // MARK: - Scopes

    private func scopes(_ tool: String, _ args: JSONObject) -> Set<Auth.Scope> {
        Auth.requiredScopes(forTool: tool, arguments: args)
    }

    func testABatchCostsTheScopeOfEveryCallInIt() {
        XCTAssertEqual(scopes("bridge_batch", ["calls": [["tool": "reminders_query"], ["tool": "calendar_query"]]]),
                       [.read])
        XCTAssertEqual(scopes("bridge_batch", ["calls": [["tool": "reminders_query"], ["tool": "reminders_create"]]]),
                       [.read, .write])
        XCTAssertEqual(scopes("bridge_batch", ["calls": [["tool": "contacts_merge"],
                                                         ["tool": "reminders_lists", "arguments": ["action": "delete"]]]]),
                       [.read, .destroy])
        // Malformed entries fail closed: an unnamed tool costs write.
        XCTAssertEqual(scopes("bridge_batch", ["calls": ["junk"]]), [.read, .write])
    }

    func testStartingAJobCostsTheScopeOfTheToolItRuns() {
        XCTAssertEqual(scopes("bridge_job", ["action": "start", "tool": "contacts_delete"]), [.read, .destroy])
        XCTAssertEqual(scopes("bridge_job", ["action": "start", "tool": "messages_send"]), [.read, .message])
        XCTAssertEqual(scopes("bridge_job", ["action": "start", "tool": "bridge_batch",
                                             "arguments": ["calls": [["tool": "notes_create"]]] as JSONObject]),
                       [.read, .write], "a job running a batch costs what the batch costs")
        for action in ["status", "result", "list", "cancel"] {
            XCTAssertEqual(scopes("bridge_job", ["action": action, "jobId": "x"]), [.read], action)
        }
    }

    func testAReadOnlyNodeCanBatchReadsAndNothingElse() {
        let caller = TailnetIdentity.Caller(address: "100.100.100.100", userLogin: "owner@example")
        let policy = Auth.parsePolicy([
            "allowedUsers": ["owner@example"],
            "nodes": ["phone": ["address": "100.100.100.100", "scopes": ["read"]]],
        ])
        func allowed(_ calls: [JSONObject]) -> Bool {
            let msg: JSONObject = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                   "params": ["name": "bridge_batch", "arguments": ["calls": calls]] as JSONObject]
            return (try? Auth.authorize(msg, as: caller, policy: policy)) != nil
        }
        XCTAssertTrue(allowed([["tool": "reminders_query"], ["tool": "bridge_ping"]]))
        XCTAssertFalse(allowed([["tool": "reminders_query"], ["tool": "reminders_create"]]))
        XCTAssertFalse(allowed([["tool": "bridge_job", "arguments": ["action": "start", "tool": "contacts_delete"]]]))
    }

    // MARK: - Load and watchdog

    func testUptimeIncludesTimeBeforeTheFirstSnapshot() throws {
        BridgeLoad.start()
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(BridgeLoad.snapshot().int("uptimeSeconds")), 1)
    }

    func testTheCallInFlightIsVisibleWhileItRunsAndClearedAfter() {
        let msg: JSONObject = ["method": "tools/call", "params": ["name": "notes_read"] as JSONObject]
        let errorsBefore = BridgeLoad.snapshot().int("errors") ?? 0
        BridgeLoad.track(msg, caller: "laptop") {
            XCTAssertEqual(BridgeLoad.inFlight?.tool, "notes_read")
            XCTAssertEqual(BridgeLoad.inFlight?.caller, "laptop")
            XCTAssertEqual(BridgeLoad.snapshot().object("inFlight")?.string("tool"), "notes_read")
            return ["result": ["isError": true] as JSONObject]
        }
        XCTAssertNil(BridgeLoad.inFlight)
        XCTAssertEqual(BridgeLoad.snapshot().int("errors"), errorsBefore + 1)
        // Not a tool call: nothing to track.
        BridgeLoad.track(["method": "tools/list"], caller: nil) {
            XCTAssertNil(BridgeLoad.inFlight)
            return nil
        }
    }

    func testWatchdogWarnsLongBeforeItExits() {
        XCTAssertEqual(Watchdog.verdict(age: 5), .fine)
        XCTAssertEqual(Watchdog.verdict(age: Watchdog.warnAfter), .warn)
        XCTAssertEqual(Watchdog.verdict(age: 15 * 60), .warn, "a 15-minute model call is legitimate")
        XCTAssertEqual(Watchdog.verdict(age: Watchdog.ceiling), .exit)
    }

    func testPingReportsLoadAndWarmth() throws {
        let server = MCPServer()
        let ping = try payload(try call(server, caller: nil, "bridge_ping", [:]))
        XCTAssertNotNil(ping.object("load")?.int("calls"))
        XCTAssertNotNil(ping.object("load")?.object("jobs"))
        XCTAssertEqual(ping.object("warm")?.string("state"), "never", "stdio never warms")
    }
}
