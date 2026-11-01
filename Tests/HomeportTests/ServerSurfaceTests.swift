import XCTest
@testable import Homeport

/// The parts of the protocol surface this release changed: projection,
/// annotations, version negotiation, free/busy gaps, the Notes lane waiter.
final class ServerSurfaceTests: XCTestCase {

    private func tool(_ name: String, _ handler: @escaping (JSONObject) throws -> Any) -> Tool {
        Tool(name: name, description: "Test", inputSchema: Schema.object([:]), handler: handler)
    }

    private func call(_ server: MCPServer, _ name: String, _ args: JSONObject, caller: String? = nil) throws -> JSONObject {
        var out: JSONObject?
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                       "params": ["name": name, "arguments": args] as JSONObject], caller: caller) { out = $0 }
        return try XCTUnwrap(try XCTUnwrap(out).object("result"))
    }

    private func payload(_ result: JSONObject) throws -> JSONObject {
        try XCTUnwrap(testPayload((result["content"] as? [JSONObject])?.first?.string("text") ?? ""))
    }

    // MARK: - fields

    func testFieldsProjectionKeepsIdAndAppliesToEveryRowArray() {
        let value: JSONObject = ["count": 1, "events": [["id": "e1", "title": "t", "notes": "long"]],
                                 "other": [["id": "x", "a": 1]], "scalar": "kept"]
        let out = Projection.apply(["title"], to: value) as! JSONObject
        XCTAssertEqual((out["events"] as? [JSONObject])?.first?.keys.sorted(), ["id", "title"])
        XCTAssertEqual((out["other"] as? [JSONObject])?.first?.keys.sorted(), ["id"])
        XCTAssertEqual(out.string("scalar"), "kept")
        XCTAssertEqual((Projection.apply(nil, to: value) as! JSONObject).count, value.count)
    }

    func testEveryListToolAdvertisesFieldsAndItIsStrippedBeforeTheHandler() throws {
        _ = MCPServer()
        for name in Projection.tools { XCTAssertTrue(MCPServer.registeredToolNames.contains(name), name) }
        var seen: JSONObject?
        let server = MCPServer(tools: [tool("calendar_query") { args in
            seen = args
            return ["events": [["id": "1", "title": "a", "notes": "b"] as JSONObject]]
        }])
        let out = try payload(try call(server, "calendar_query", ["fields": ["title"]]))
        XCTAssertNil(seen?["fields"], "the handler never sees the projection")
        XCTAssertEqual((out["events"] as? [JSONObject])?.first?.keys.sorted(), ["id", "title"])
    }

    // MARK: - Annotations and handshake

    func testAnnotationsFollowTheScopeTables() {
        let empty = Schema.object([:])
        let read = MCPServer.annotations(for: "calendar_query", schema: empty)
        XCTAssertEqual(read.bool("readOnlyHint"), true)
        XCTAssertEqual(read.bool("destructiveHint"), false)
        let lists = MCPServer.annotations(for: "reminders_lists", schema: empty)
        XCTAssertEqual(lists.bool("readOnlyHint"), false, "its delete action decides")
        XCTAssertEqual(lists.bool("destructiveHint"), true)
        let send = MCPServer.annotations(for: "messages_send", schema: Schema.object(["confirmSend": Schema.boolean("")]))
        XCTAssertEqual(send.bool("destructiveHint"), true)
        XCTAssertEqual(send.bool("openWorldHint"), true)
        XCTAssertEqual(MCPServer.annotations(for: "maps_search", schema: empty).bool("openWorldHint"), true)
        XCTAssertEqual(read.string("title"), "Calendar Query")
    }

    func testToolsListCarriesAnnotations() throws {
        var out: JSONObject?
        MCPServer().handle(["jsonrpc": "2.0", "id": 1, "method": "tools/list"]) { out = $0 }
        let tools = try XCTUnwrap(out?.object("result")?["tools"] as? [JSONObject])
        XCTAssertTrue(tools.allSatisfy { $0.object("annotations") != nil })
    }

    func testProtocolVersionIsNegotiatedNotEchoed() {
        XCTAssertEqual(MCPServer.negotiatedProtocolVersion("2025-03-26"), "2025-03-26")
        XCTAssertEqual(MCPServer.negotiatedProtocolVersion("2099-01-01"), MCPServer.supportedProtocolVersions[0])
        XCTAssertEqual(MCPServer.negotiatedProtocolVersion(nil), MCPServer.supportedProtocolVersions[0])
    }

    func testPingReportsLimitsAndTimeZone() throws {
        let ping = try payload(try call(MCPServer(), "bridge_ping", [:]))
        XCTAssertEqual(ping.string("timeZone"), TimeZone.current.identifier)
        XCTAssertEqual(ping.object("limits")?.int("readSeconds"), 15)
        XCTAssertEqual(ping.object("limits")?.int("batchMaxCalls"), BridgeTools.maxBatchCalls)
        XCTAssertNotNil(ping.object("capabilities")?.string("messagesRead"))
    }

    // MARK: - Free/busy gaps

    func testFreeGapsMergeOverlapsAndClipToTheRange() {
        let t0 = Date(timeIntervalSince1970: 0)
        func at(_ m: Double) -> Date { t0.addingTimeInterval(m * 60) }
        let range = CalendarTools.Block(start: at(0), end: at(120))
        let busy = [CalendarTools.Block(start: at(30), end: at(60)),
                    CalendarTools.Block(start: at(50), end: at(70)),     // overlaps the first
                    CalendarTools.Block(start: at(-10), end: at(10)),    // starts before the range
                    CalendarTools.Block(start: at(110), end: at(200))]   // ends after it
        let gaps = CalendarTools.freeGaps(in: range, busy: busy)
        XCTAssertEqual(gaps.map { ($0.start.timeIntervalSince(t0) / 60, $0.end.timeIntervalSince(t0) / 60) }.map { "\($0.0)-\($0.1)" },
                       ["10.0-30.0", "70.0-110.0"])
        XCTAssertEqual(CalendarTools.freeGaps(in: range, busy: []).count, 1)
        XCTAssertTrue(CalendarTools.freeGaps(in: range, busy: [range]).isEmpty)
    }

    // MARK: - Notes lane waiter

    func testOneWaiterPerCallerThenBusy() {
        let lane = NotesLane()
        let entered = expectation(description: "holder in")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? lane.perform { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
        }
        wait(for: [entered], timeout: 1)
        // Same caller twice: the second is refused at once while the first waits.
        let waiting = expectation(description: "first waiter admitted after release")
        DispatchQueue.global().async {
            let got = try? lane.perform(waitingAs: "http:laptop", until: Date().addingTimeInterval(2)) { 1 }
            XCTAssertEqual(got, 1)
            waiting.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(lane.status.int("waiting"), 1)
        XCTAssertThrowsError(try lane.perform(waitingAs: "http:laptop", until: Date().addingTimeInterval(1)) { 2 })
        // A deadline that passes while waiting is BUSY, not a hang.
        let started = Date()
        XCTAssertThrowsError(try lane.perform(waitingAs: "http:phone", until: Date().addingTimeInterval(0.1)) { 3 })
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        release.signal()
        wait(for: [waiting], timeout: 2)
        XCTAssertEqual(lane.status.int("waiting"), 0)
        XCTAssertTrue(lane.usedWithin(5))
    }

    // MARK: - Jobs: cancel while running, wait, adoption, persistence

    func testARunningJobCanBeCancelledAndWaitedFor() throws {
        let store = JobStore()
        let (job, _) = try store.create(tool: "reminders_bulk_update", owner: "http:laptop")
        XCTAssertTrue(store.markRunning(job.id))
        XCTAssertFalse(store.isCancelRequested(job.id))
        let cancelled = try store.cancel(job.id, owner: "http:laptop")
        XCTAssertEqual(cancelled.state, .running)
        XCTAssertTrue(store.isCancelRequested(job.id))
        XCTAssertEqual(cancelled.json(withResult: false).bool("cancelRequested"), true)
        store.progress(job.id, done: 3, total: 10)
        XCTAssertEqual(try store.get(job.id, owner: "http:laptop").json(withResult: false).object("progress")?.int("done"), 3)
        // Work that honoured the cancel reports as cancelled; work that outran it keeps its outcome.
        store.finish(job.id, text: "Error: CANCELLED: stopped", isError: true)
        XCTAssertEqual(try store.get(job.id, owner: "http:laptop").state, .cancelled)

        let (second, _) = try store.create(tool: "bridge_ping", owner: "http:laptop")
        XCTAssertTrue(store.markRunning(second.id))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { store.finish(second.id, text: "{}", isError: false) }
        let started = Date()
        let done = try store.wait(second.id, owner: "http:laptop", seconds: 5)
        XCTAssertEqual(done.state, .done)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testFinishedJobsSurviveARestartWhenADirectoryIsGiven() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jobs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JobStore(directory: dir)
        let job = try store.adopt(tool: "notes_query", owner: "http:laptop")
        XCTAssertEqual(job.state, .running)
        XCTAssertTrue(job.promoted)
        store.finish(job.id, text: "{\"count\":1}", isError: false)
        let (queued, _) = try store.create(tool: "bridge_ping", owner: "http:laptop")

        let restarted = JobStore(directory: dir)
        let restored = try restarted.get(job.id, owner: "http:laptop")
        XCTAssertEqual(restored.state, .done)
        XCTAssertEqual(restored.text, "{\"count\":1}")
        XCTAssertTrue(restored.json(withResult: true).bool("promoted") == true)
        XCTAssertThrowsError(try restarted.get(queued.id, owner: "http:laptop"), "only finished jobs persist")
        XCTAssertThrowsError(try restarted.get(job.id, owner: "http:phone"), "still per owner")
    }

    func testASlowReadIsPromotedToAJobAndItsResultArrivesThere() throws {
        let lane = CallDispatcher(notes: NotesLane(), eventKit: DispatchQueue(label: "test.promote"),
                                  readBudget: 0.2, writeBudget: 0.3)
        let release = DispatchSemaphore(value: 0)
        let server = MCPServer(tools: BridgeTools.all + [tool("calendar_query") { _ in
            _ = release.wait(timeout: .now() + 5)
            return ["events": [], "late": true]
        }], dispatcher: lane)
        let timedOut = expectation(description: "promoted reply")
        var jobId: String?
        server.dispatch(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                         "params": ["name": "calendar_query", "arguments": [:]] as JSONObject], caller: "laptop") { reply in
            let text = ((reply?.object("result"))?["content"] as? [JSONObject])?.first?.string("text") ?? ""
            XCTAssertTrue(text.contains("still running as background job"), text)
            jobId = text.components(separatedBy: "background job ").last?.split(separator: ".").first.map(String.init)
            timedOut.fulfill()
        }
        wait(for: [timedOut], timeout: 2)
        let id = try XCTUnwrap(jobId)
        XCTAssertEqual(try payload(try call(server, "bridge_job", ["action": "status", "jobId": id], caller: "laptop")).string("state"), "running")
        release.signal()
        let result = try payload(try call(server, "bridge_job", ["action": "result", "jobId": id, "waitSeconds": 3], caller: "laptop"))
        XCTAssertEqual(result.string("state"), "done")
        XCTAssertTrue(result.string("result")?.contains("\"late\":true") == true, "\(result)")
        XCTAssertEqual(result.bool("promoted"), true)
    }

    func testBatchReportsProgressToItsJob() throws {
        let server = MCPServer()
        var seen: [(Int, Int?)] = []
        Progress.with({ done, total, _ in seen.append((done, total)) }) {
            var out: JSONObject?
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                           "params": ["name": "bridge_batch",
                                      "arguments": ["calls": [["tool": "bridge_ping"], ["tool": "bridge_ping"]]] as JSONObject] as JSONObject]) { out = $0 }
            XCTAssertNotNil(out)
        }
        // handle() installs its own sink; the batch's reports reach it, not ours.
        XCTAssertTrue(seen.isEmpty)
        var notifications: [JSONObject] = []
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                       "params": ["name": "bridge_batch", "_meta": ["progressToken": "p1"] as JSONObject,
                                  "arguments": ["calls": [["tool": "bridge_ping"], ["tool": "bridge_ping"]]] as JSONObject] as JSONObject],
                      notify: { notifications.append($0) }) { _ in }
        XCTAssertEqual(notifications.count, 2)
        XCTAssertEqual(notifications.first?.string("method"), "notifications/progress")
        XCTAssertEqual(notifications.last?.object("params")?.int("progress"), 2)
        XCTAssertEqual(notifications.last?.object("params")?.int("total"), 2)
    }
}
