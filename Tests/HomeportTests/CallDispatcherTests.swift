import XCTest
@testable import Homeport

final class CallDispatcherTests: XCTestCase {
    private func message(_ tool: String, _ args: JSONObject = [:], id: Int = 1) -> JSONObject {
        ["jsonrpc": "2.0", "id": id, "method": "tools/call",
         "params": ["name": tool, "arguments": args] as JSONObject]
    }

    private func tool(_ name: String, handler: @escaping (JSONObject) throws -> Any) -> Tool {
        Tool(name: name, description: "Test", inputSchema: Schema.object([:]), handler: handler)
    }

    private func dispatcher(read: TimeInterval = 0.15, write: TimeInterval = 0.3) -> CallDispatcher {
        CallDispatcher(notes: NotesLane(), eventKit: DispatchQueue(label: "test.eventkit"),
                       readBudget: read, writeBudget: write)
    }

    private func text(_ reply: JSONObject?) -> String { String(describing: reply ?? [:]) }

    func testCalendarAndEveryOtherDomainAnswerWhileNotesIsStuck() {
        let lane = dispatcher(read: 1)
        let entered = expectation(description: "Notes entered")
        let release = DispatchSemaphore(value: 0)
        let notesReply = expectation(description: "Notes finished")
        let others = ["calendar_query", "reminders_query", "contacts_query", "voicememos_list", "messages_query", "bridge_ping"]
        let server = MCPServer(tools: [tool("notes_attachments") { _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return ["folders": []]
        }] + others.map { name in tool(name) { _ in ["ok": true] } })
        server.dispatch(message("notes_attachments"), dispatcher: lane) { _ in notesReply.fulfill() }
        wait(for: [entered], timeout: 1)
        defer { release.signal() }
        XCTAssertEqual(lane.notes.status.string("state"), "busy")
        XCTAssertNotNil(lane.notes.status.string("busySince"))
        let started = Date()
        let replies = others.map { name -> XCTestExpectation in
            let reply = expectation(description: name)
            server.dispatch(message(name), dispatcher: lane) { result in
                XCTAssertEqual(result?.object("result")?.bool("isError"), false)
                reply.fulfill()
            }
            return reply
        }
        wait(for: replies, timeout: 0.5)
        print("TIMING: all non-Notes domains while Notes stuck: \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        release.signal()
        wait(for: [notesReply], timeout: 1)
        XCTAssertEqual(lane.notes.status.string("state"), "idle")
        XCTAssertNotNil(lane.notes.status.int("lastCallMs"))
    }

    func testDeadlineBusyAdmissionRecoveryAndSingleReply() {
        let lane = dispatcher()
        let entered = expectation(description: "Notes entered")
        let timedOut = expectation(description: "deadline")
        timedOut.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        let server = MCPServer(tools: [tool("notes_attachments") { _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            returned.signal()
            return ["folders": []]
        }, tool("notes_query") { _ in try CallDeadline.performNotes { ["notes": []] } }])
        let started = Date()
        server.dispatch(message("notes_attachments"), dispatcher: lane) { result in
            // A started read that misses its deadline keeps running as a job.
            XCTAssertTrue(self.text(result).contains("BUSY: Notes is slow"), self.text(result))
            XCTAssertTrue(self.text(result).contains("background job"), self.text(result))
            timedOut.fulfill()
        }
        wait(for: [entered, timedOut], timeout: 1)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, lane.readBudget * 0.8)
        XCTAssertLessThan(elapsed, 0.8)
        print("TIMING: Notes deadline (150 ms budget): \(Int(elapsed * 1000)) ms")
        XCTAssertEqual(lane.notes.status.string("state"), "stuck", "timeout must not release an outstanding Apple Event")
        let busy = expectation(description: "busy without entering handler")
        server.dispatch(message("notes_query"), dispatcher: lane) { result in
            XCTAssertTrue(self.text(result).contains("The AppleScript fallback did not start"))
            busy.fulfill()
        }
        wait(for: [busy], timeout: 1)
        release.signal()
        XCTAssertEqual(returned.wait(timeout: .now() + 1), .success)
        // Wait for the reservation to release before checking recovery.
        let recovered = expectation(description: "lane recovered")
        DispatchQueue.global().async {
            let end = Date().addingTimeInterval(1)
            while lane.notes.status.string("state") != "idle", Date() < end { Thread.sleep(forTimeInterval: 0.001) }
            server.dispatch(self.message("notes_query"), dispatcher: lane) { result in
                XCTAssertEqual(result?.object("result")?.bool("isError"), false)
                recovered.fulfill()
            }
        }
        wait(for: [recovered], timeout: 2)
        XCTAssertEqual(lane.notes.status.string("state"), "idle")
    }

    func testStdioParsingDoesNotBlockOnNotesAndKeepsRequestIDs() {
        let entered = expectation(description: "stdio Notes started")
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "stdio Notes reply")
        let server = MCPServer(tools: [tool("notes_folders") { _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return ["folders": []]
        }, tool("calendar_query") { _ in ["events": []] }])
        server.handleRawLine(String(data: JSON.line(message("notes_folders", id: 11)), encoding: .utf8)!) { result in
            XCTAssertEqual(result.int("id"), 11)
            finished.fulfill()
        }
        wait(for: [entered], timeout: 1)
        let calendar = expectation(description: "stdio calendar reply")
        server.handleRawLine(String(data: JSON.line(message("calendar_query", id: 12)), encoding: .utf8)!) { result in
            XCTAssertEqual(result.int("id"), 12)
            calendar.fulfill()
        }
        wait(for: [calendar], timeout: 0.5)
        release.signal()
        wait(for: [finished], timeout: 1)
    }

    func testNotesWriteDoesNotOccupyOtherToolsLane() {
        let lane = dispatcher(read: 1, write: 1)
        let entered = expectation(description: "write reached Notes")
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "write returned")
        let server = MCPServer(tools: [tool("notes_create") { _ in
            try lane.notes.perform {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            return ["ok": true]
        }, tool("voicememos_list") { _ in ["recordings": []] }])
        server.dispatch(message("notes_create"), dispatcher: lane) { _ in finished.fulfill() }
        wait(for: [entered], timeout: 1)
        let listed = expectation(description: "Voice Memos still answers")
        server.dispatch(message("voicememos_list"), dispatcher: lane) { result in
            XCTAssertEqual(result?.object("result")?.bool("isError"), false)
            listed.fulfill()
        }
        wait(for: [listed], timeout: 0.5)
        release.signal()
        wait(for: [finished], timeout: 1)
    }

    func testQueuedCallExpiresWithoutEverRunning() {
        let queue = DispatchQueue(label: "test.blocked.eventkit")
        let release = DispatchSemaphore(value: 0)
        queue.async { _ = release.wait(timeout: .now() + 5) }
        let lane = CallDispatcher(notes: NotesLane(), eventKit: queue, readBudget: 0.1, writeBudget: 0.1)
        let server = MCPServer(tools: [tool("reminders_create") { _ in
            XCTFail("expired queued writes must never run")
            return [:] as JSONObject
        }])
        let reply = expectation(description: "queued timeout")
        server.dispatch(message("reminders_create"), dispatcher: lane) { result in
            XCTAssertTrue(self.text(result).contains("TIMEOUT:"))
            XCTAssertTrue(self.text(result).contains("This call did not start"))
            reply.fulfill()
        }
        wait(for: [reply], timeout: 1)
        release.signal()
        queue.sync {} // drain the canceled work item and prove it didn't mutate anything
    }

    func testTimedOutWriteCachesLateSuccessAndReservesKeyAcrossLanes() {
        let queue = DispatchQueue(label: "test.eventkit")
        let lane = CallDispatcher(notes: NotesLane(), eventKit: queue, readBudget: 0.1, writeBudget: 0.1)
        let release = DispatchSemaphore(value: 0)
        let key = UUID().uuidString
        let timeout = expectation(description: "write timeout")
        timeout.assertForOverFulfill = true
        let server = MCPServer(tools: [tool("reminders_create") { _ in
            _ = release.wait(timeout: .now() + 5)
            return ["id": "test-id"]
        }, tool("notes_create") { _ in
            XCTFail("same caller/key must not execute across lanes")
            return [:] as JSONObject
        }])
        server.dispatch(message("reminders_create", ["idempotencyKey": key]), dispatcher: lane) { result in
            XCTAssertTrue(self.text(result).contains("write may still complete"))
            timeout.fulfill()
        }
        wait(for: [timeout], timeout: 1)
        let conflict = expectation(description: "in-flight reservation")
        server.dispatch(message("notes_create", ["idempotencyKey": key]), dispatcher: lane) { result in
            XCTAssertTrue(self.text(result).contains("idempotencyKey is still running"))
            conflict.fulfill()
        }
        wait(for: [conflict], timeout: 1)
        release.signal()
        queue.sync {}
        let replay = expectation(description: "late success replays")
        server.dispatch(message("reminders_create", ["idempotencyKey": key]), dispatcher: lane) { result in
            XCTAssertTrue(self.text(result).contains("replayed"))
            replay.fulfill()
        }
        wait(for: [replay], timeout: 1)
    }

    func testBudgetsAndNotesReservationSurvivesThrow() throws {
        let lane = CallDispatcher()
        XCTAssertEqual(lane.budget(tool: "notes_read"), 15)
        XCTAssertEqual(lane.budget(tool: "calendar_query"), 15)
        XCTAssertEqual(lane.budget(tool: "notes_create"), 45)
        XCTAssertEqual(lane.budget(tool: "notes_append"), 45)
        XCTAssertEqual(lane.budget(tool: "calendar_calendars", arguments: ["action": "list"]), 15)
        XCTAssertEqual(lane.budget(tool: "calendar_calendars", arguments: ["action": "delete"]), 45)
        let notes = NotesLane()
        XCTAssertThrowsError(try notes.perform { throw ToolError("test") })
        XCTAssertEqual(notes.status.string("state"), "idle")
        XCTAssertEqual(try notes.perform { try notes.perform { 42 } }, 42)
    }

    func testDeadlineContextRefusesMoreWorkAfterTimeout() {
        let expired = CallDeadline(seconds: 0)
        expired.withContext {
            do { try CallDeadline.check(); XCTFail("expired context must reject work") }
            catch { XCTAssertTrue(String(describing: error).contains("TIMEOUT:")) }
        }
        XCTAssertNoThrow(try CallDeadline.check())
        XCTAssertFalse(expired.begin())
        XCTAssertFalse(expired.finish())
        XCTAssertEqual(expired.expire(), false)
        XCTAssertNil(expired.expire())
    }

    func testRealPingIsImmediateAndReportsNotesState() {
        let entered = expectation(description: "Notes occupied")
        let release = DispatchSemaphore(value: 0)
        let returned = expectation(description: "Notes returned")
        DispatchQueue.global().async {
            CallDeadline(seconds: 0).withContext {
                try? BridgeQueue.notes.perform {
                    entered.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
            returned.fulfill()
        }
        wait(for: [entered], timeout: 1)
        let reply = expectation(description: "ping")
        let start = Date()
        MCPServer().dispatch(message("bridge_ping")) { result in
            let content = result?.object("result")?.array("content")?.first as? JSONObject
            XCTAssertTrue((content?.string("text") ?? "").contains("busySince"))
            XCTAssertTrue((content?.string("text") ?? "").contains("stuck"))
            reply.fulfill()
        }
        wait(for: [reply], timeout: 0.5)
        print("TIMING: real bridge_ping with Notes stuck: \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        release.signal()
        wait(for: [returned], timeout: 1)
    }
}
