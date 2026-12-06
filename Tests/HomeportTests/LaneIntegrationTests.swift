import XCTest
@testable import Homeport

final class LaneIntegrationTests: XCTestCase {
    private func tool(_ name: String, _ handler: @escaping (JSONObject) throws -> Any) -> Tool {
        Tool(name: name, description: "Test", inputSchema: Schema.object([:]), handler: handler)
    }

    private func message(_ name: String, _ args: JSONObject = [:]) -> JSONObject {
        ["id": 1, "method": "tools/call", "params": ["name": name, "arguments": args]]
    }

    private func call(_ server: MCPServer, _ name: String, _ args: JSONObject = [:]) throws -> JSONObject {
        let replied = expectation(description: name)
        var result: JSONObject?
        server.dispatch(message(name, args)) { reply in
            result = reply?.object("result")
            replied.fulfill()
        }
        wait(for: [replied], timeout: 2)
        return try XCTUnwrap(result)
    }

    private func payload(_ result: JSONObject) throws -> JSONObject {
        let text = (result["content"] as? [JSONObject])?.first?.string("text") ?? ""
        return try XCTUnwrap(testPayload(text), text)
    }

    private func waitUntil(_ condition: @escaping () -> Bool) {
        let done = expectation(description: "state settled")
        DispatchQueue.global().async {
            let end = Date().addingTimeInterval(2)
            while Date() < end {
                if condition() { done.fulfill(); return }
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        wait(for: [done], timeout: 3)
    }

    func testDatabaseReadsStayFastBehindBusyAndStuckNotesLane() throws {
        let fixture = try NotesDatabaseTests.Fixture()
        try fixture.note(100, folder: 10)
        let database = NotesDatabase(source: fixture.url)
        _ = try database.snapshot()
        let lane = CallDispatcher(notes: NotesLane(), readBudget: 2)
        let entered = expectation(description: "Apple Event stand-in entered")
        let returned = expectation(description: "Apple Event stand-in returned")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let holder = CallDeadline(seconds: 1)
        DispatchQueue.global().async {
            holder.withContext {
                try? lane.notes.perform {
                    entered.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
            returned.fulfill()
        }
        wait(for: [entered], timeout: 1)
        let server = MCPServer(tools: [
            tool("notes_query") { _ in
                let snapshot = try XCTUnwrap(database.available())
                return ["notes": try NotesStore.search(snapshot: snapshot, query: nil, folder: nil,
                    limit: 25, searchBody: true, readBody: { _ in
                        XCTFail("decoded bodies need no Apple Event")
                        return [:]
                    })]
            },
            tool("notes_folders") { _ in
                ["folders": NoteFolders.from(try XCTUnwrap(database.available()), hidden: []).map(\.json)]
            },
            tool("notes_read") { _ in
                let note = try XCTUnwrap(database.available()?.notes.first)
                return note.body(text: try XCTUnwrap(note.text))
            }
        ], dispatcher: lane)
        for state in ["busy", "stuck"] {
            if state == "stuck" { waitUntil { holder.remaining == 0 } }
            XCTAssertEqual(lane.notes.status.string("state"), state)
            for name in ["notes_query", "notes_folders", "notes_read"] {
                var timings: [Double] = []
                for _ in 0..<10 {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let result = try call(server, name)
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    XCTAssertEqual(result.bool("isError"), false)
                    XCTAssertFalse(try payload(result).isEmpty)
                    XCTAssertLessThan(elapsed, 100)
                    timings.append(elapsed)
                }
                print("TIMING: DB-backed \(name) behind \(state) Notes: max \(timings.max()!) ms; 0/10 failures")
            }
            XCTAssertEqual(lane.notes.status.int("waiting"), 0)
        }
        release.signal()
        wait(for: [returned], timeout: 1)
    }

    func testOnlyDatabaseCapableReadVariantsBypassNotesLaneAndKeepItWarm() throws {
        let lane = CallDispatcher(notes: NotesLane())
        let server = MCPServer(tools: NotesTools.all.map { original in
            Tool(name: original.name, description: "Test", inputSchema: original.inputSchema,
                 handler: { _ in ["ok": true] })
        }, dispatcher: lane)
        XCTAssertFalse(lane.notes.usedWithin(5))
        XCTAssertEqual(try call(server, "notes_query").bool("isError"), false)
        XCTAssertTrue(lane.notes.usedWithin(5), "database reads must keep adaptive warm-up active")
        XCTAssertEqual(lane.notes.status.string("state"), "idle")
        let entered = expectation(description: "stuck Notes occupied")
        let returned = expectation(description: "stuck holder returned")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        DispatchQueue.global().async {
            CallDeadline(seconds: 0).withContext {
                try? lane.notes.perform {
                    entered.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
            returned.fulfill()
        }
        wait(for: [entered], timeout: 1)
        let reads: [(String, JSONObject)] = [
            ("notes_query", [:]), ("notes_folders", [:]), ("notes_folders", ["action": "list"]),
            ("notes_read", [:]), ("notes_read", ["html": false])
        ]
        for (name, args) in reads {
            XCTAssertEqual(try call(server, name, args).bool("isError"), false, name)
        }
        let scripts: [(String, JSONObject)] = [
            ("notes_read", ["html": true]), ("notes_attachments", [:]),
            ("notes_folders", ["action": "create"]), ("notes_folders", ["action": "rename"]),
            ("notes_create", [:]), ("notes_append", [:]), ("notes_update", [:])
        ]
        for (name, args) in scripts {
            let result = try call(server, name, args)
            XCTAssertEqual(result.bool("isError"), true, name)
            XCTAssertTrue(String(describing: result).contains(NotesLane.stuckMessage))
        }
        release.signal()
        wait(for: [returned], timeout: 1)
    }

    func testDecodeFallbackWaitsOncePerCallerAndRunsAfterRelease() throws {
        let fixture = try NotesDatabaseTests.Fixture()
        try fixture.note(100, folder: 10, corrupt: true)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        let lane = CallDispatcher(notes: NotesLane(), readBudget: 2)
        let entered = expectation(description: "Notes occupied")
        let returned = expectation(description: "holder returned")
        let completed = expectation(description: "fallback completed")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        DispatchQueue.global().async {
            try? lane.notes.perform {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            returned.fulfill()
        }
        wait(for: [entered], timeout: 1)
        let server = MCPServer(tools: [tool("notes_query") { _ in
            ["notes": try NotesStore.search(snapshot: snapshot, query: nil, folder: nil,
                limit: 25, searchBody: true, readBody: { _ in
                    // No application or TCC access: exercise the real runner with a literal.
                    let text = try NotesStore.run("return \"Synthetic body\"").stringValue ?? ""
                    return ["body": text, "folder": "Ideas", "title": "A note"]
                })]
        }], dispatcher: lane)
        server.dispatch(message("notes_query")) { reply in
            XCTAssertEqual(reply?.object("result")?.bool("isError"), false)
            XCTAssertTrue(String(describing: reply).contains("Synthetic body"))
            completed.fulfill()
        }
        waitUntil { lane.notes.status.int("waiting") == 1 }
        let start = Date()
        let refused = try call(server, "notes_query")
        XCTAssertEqual(refused.bool("isError"), true)
        XCTAssertTrue(String(describing: refused).contains(NotesLane.busyMessage))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
        release.signal()
        wait(for: [returned, completed], timeout: 2)
        XCTAssertEqual(lane.notes.status.string("state"), "idle")
    }

    func testPendingWriteFallbackKeepsDeadlineAndStuckRefusal() throws {
        let fixture = try NotesDatabaseTests.Fixture()
        try fixture.note(100, folder: 10)
        let database = NotesDatabase(source: fixture.url)
        _ = try database.snapshot()
        database.invalidate(afterWrite: true)
        XCTAssertNil(database.available())
        let lane = CallDispatcher(notes: NotesLane(), readBudget: 1.2)
        let entered = expectation(description: "Notes occupied")
        let returned = expectation(description: "holder returned")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let holder = CallDeadline(seconds: 0.4)
        DispatchQueue.global().async {
            holder.withContext {
                try? lane.notes.perform {
                    entered.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
            returned.fulfill()
        }
        wait(for: [entered], timeout: 1)
        let server = MCPServer(tools: [tool("notes_folders") { _ in
            XCTAssertNil(database.available())
            // Invalid source proves that refusal happens before script compilation.
            _ = try NotesStore.run("this is not valid AppleScript !")
            XCTFail("fallback must not run while Notes is occupied")
            return [:] as JSONObject
        }], dispatcher: lane)
        let start = Date()
        let busy = try call(server, "notes_folders")
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.6)
        XCTAssertTrue(String(describing: busy).contains(NotesLane.busyMessage))
        XCTAssertTrue(String(describing: busy).contains("fallback did not start"))
        XCTAssertEqual(busy.bool("isError"), true)
        waitUntil { holder.remaining == 0 }
        let stuckStart = Date()
        let stuck = try call(server, "notes_folders")
        XCTAssertTrue(String(describing: stuck).contains(NotesLane.stuckMessage))
        XCTAssertEqual(stuck.bool("isError"), true)
        XCTAssertLessThan(Date().timeIntervalSince(stuckStart), 0.1)
        XCTAssertEqual(lane.notes.status.int("waiting"), 0)
        release.signal()
        wait(for: [returned], timeout: 1)
    }

    func testNotesFailFastAfterHolderDeadlineAndRecoverWhenItReturns() throws {
        let lane = CallDispatcher(notes: NotesLane(), eventKit: DispatchQueue(label: "test.stuck.eventkit"),
                                  readBudget: 1.1)
        let entered = expectation(description: "Notes entered")
        let timedOut = expectation(description: "holder deadline")
        timedOut.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let server = MCPServer(tools: [
            tool("notes_folders") { _ in
                try lane.notes.perform {
                    entered.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                }
                return ["folders": []]
            },
            tool("notes_query") { _ in ["notes": []] },
            tool("notes_attachments") { _ in
                XCTFail("an Apple Event must not enter a stuck Notes lane")
                return [:] as JSONObject
            },
            tool("notes_create") { _ in
                XCTFail("a write must not enter a stuck Notes lane")
                return [:] as JSONObject
            }
        ], dispatcher: lane)
        server.dispatch(message("notes_folders")) { reply in
            XCTAssertEqual(reply?.object("result")?.bool("isError"), true)
            timedOut.fulfill()
        }
        wait(for: [entered, timedOut], timeout: 2)
        XCTAssertEqual(lane.notes.status.string("state"), "stuck")
        XCTAssertNotNil(lane.notes.status.string("busySince"))
        for name in ["notes_attachments", "notes_create"] {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try call(server, name)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            XCTAssertEqual(result.bool("isError"), true)
            let text = (result["content"] as? [JSONObject])?.first?.string("text") ?? ""
            XCTAssertTrue(text.contains("Error: " + NotesLane.stuckMessage + " This call did not start."), text)
            XCTAssertLessThan(elapsed, 100)
            XCTAssertEqual(lane.notes.status.int("waiting"), 0)
            print("TIMING: \(name) while Notes holder timed out: \(elapsed) ms")
        }
        release.signal()
        waitUntil { lane.notes.status.string("state") == "idle" && BridgeLoad.inFlight == nil }
        XCTAssertEqual(try call(server, "notes_query").bool("isError"), false)
    }

    func testBatchUsesNotesLaneAndCannotStartWritesAfterItsDeadline() throws {
        let lane = CallDispatcher(notes: NotesLane(), eventKit: DispatchQueue(label: "test.batch.eventkit"),
                                  readBudget: 0.2, writeBudget: 0.3, jobBudget: 0.3)
        let entered = expectation(description: "nested Notes entered")
        let timedOut = expectation(description: "batch deadline")
        timedOut.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let server = MCPServer(tools: BridgeTools.all + [
            tool("notes_create") { _ in
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return ["id": "synthetic-note"]
            },
            tool("reminders_create") { _ in
                XCTFail("a batch must not start another write after its deadline")
                return [:] as JSONObject
            },
            tool("calendar_query") { _ in ["events": []] }
        ], dispatcher: lane)
        server.dispatch(message("bridge_batch", ["calls": [["tool": "notes_create"], ["tool": "reminders_create"]]])) { reply in
            XCTAssertTrue(String(describing: reply).contains("write may still complete"))
            timedOut.fulfill()
        }
        wait(for: [entered], timeout: 1)
        XCTAssertEqual(lane.notes.status.string("state"), "busy")
        XCTAssertEqual(try call(server, "calendar_query").bool("isError"), false)
        wait(for: [timedOut], timeout: 2)
        waitUntil { BridgeLoad.inFlight?.tool == "notes_create" }
        // Finishing a second lane must not hide the outstanding Notes work.
        XCTAssertEqual(try call(server, "calendar_query").bool("isError"), false)
        XCTAssertEqual(BridgeLoad.inFlight?.tool, "notes_create")
        release.signal()
        waitUntil { lane.notes.status.string("state") == "idle" && BridgeLoad.inFlight == nil }
    }

    func testJobUsesNotesLaneAndControlsAnswerAfterItsDeadline() throws {
        let lane = CallDispatcher(notes: NotesLane(), eventKit: DispatchQueue(label: "test.job.eventkit"),
                                  readBudget: 0.2, writeBudget: 0.3, jobBudget: 0.3)
        let entered = expectation(description: "job Notes entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let key = UUID().uuidString
        let server = MCPServer(tools: BridgeTools.all + [
            tool("notes_create") { _ in
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return ["id": "synthetic-note"]
            }, tool("calendar_query") { _ in ["events": []] }
        ], dispatcher: lane)
        let started = try payload(call(server, "bridge_job", ["action": "start", "tool": "notes_create",
                                                             "arguments": ["idempotencyKey": key]]))
        let id = try XCTUnwrap(started.string("jobId"))
        wait(for: [entered], timeout: 1)
        XCTAssertEqual(try call(server, "calendar_query").bool("isError"), false)
        let running = try payload(call(server, "bridge_job", ["action": "status", "jobId": id]))
        XCTAssertEqual(running.string("state"), "running")
        waitUntil { (try? JobStore.shared.get(id, owner: "stdio"))?.state == .failed }
        let failed = try payload(call(server, "bridge_job", ["action": "result", "jobId": id]))
        XCTAssertTrue(failed.string("result")?.contains("write may still complete") == true)
        XCTAssertEqual(BridgeLoad.inFlight?.job, id)
        XCTAssertEqual(lane.notes.status.string("state"), "stuck")
        release.signal()
        waitUntil { lane.notes.status.string("state") == "idle" && BridgeLoad.inFlight == nil }
        let replay = try payload(call(server, "notes_create", ["idempotencyKey": key]))
        XCTAssertEqual(replay.bool("replayed"), true)
    }

    func testQueuedJobCanBeCancelledAndTimeoutCannotOverwriteCancellation() throws {
        let queue = DispatchQueue(label: "test.cancel.eventkit")
        let lane = CallDispatcher(notes: NotesLane(), eventKit: queue, readBudget: 0.1, writeBudget: 0.1, jobBudget: 0.1)
        let release = DispatchSemaphore(value: 0)
        queue.async { _ = release.wait(timeout: .now() + 5) }
        defer { release.signal() }
        let server = MCPServer(tools: BridgeTools.all + [tool("reminders_create") { _ in
            XCTFail("cancelled job must not execute")
            return [:] as JSONObject
        }], dispatcher: lane)
        let started = try payload(call(server, "bridge_job", ["action": "start", "tool": "reminders_create"]))
        let id = try XCTUnwrap(started.string("jobId"))
        let cancelled = try payload(call(server, "bridge_job", ["action": "cancel", "jobId": id]))
        XCTAssertEqual(cancelled.string("state"), "cancelled")
        let elapsed = expectation(description: "job deadline passed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { elapsed.fulfill() }
        wait(for: [elapsed], timeout: 1)
        release.signal()
        queue.sync {}
        let after = try payload(call(server, "bridge_job", ["action": "result", "jobId": id]))
        XCTAssertEqual(after.string("state"), "cancelled")
        XCTAssertNil(after["startedAt"])
    }

    func testBackgroundBatchCanOutliveTransportBudgetAndStillUsesDomainLanes() throws {
        let queue = DispatchQueue(label: "test.long-job.eventkit")
        let lane = CallDispatcher(notes: NotesLane(), eventKit: queue,
                                  readBudget: 0.05, writeBudget: 0.05, jobBudget: 1)
        let entered = expectation(description: "background write entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let server = MCPServer(tools: BridgeTools.all + [tool("notes_create") { _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            try CallDeadline.check()
            // A Notes operation can hop to EventKit without occupying that queue.
            return queue.sync { ["ok": true] }
        }], dispatcher: lane)
        let started = try payload(call(server, "bridge_job", ["action": "start", "tool": "bridge_batch",
            "arguments": ["calls": [["tool": "notes_create"]]]]))
        let id = try XCTUnwrap(started.string("jobId"))
        wait(for: [entered], timeout: 1)
        let elapsed = expectation(description: "transport budget passed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { elapsed.fulfill() }
        wait(for: [elapsed], timeout: 1)
        XCTAssertEqual(try payload(call(server, "bridge_job", ["action": "status", "jobId": id])).string("state"), "running")
        release.signal()
        waitUntil { (try? JobStore.shared.get(id, owner: "stdio"))?.state.isFinished == true }
        let result = try payload(call(server, "bridge_job", ["action": "result", "jobId": id]))
        XCTAssertEqual(result.string("state"), "done")
        let batch = try XCTUnwrap(testPayload(result.string("result") ?? ""))
        XCTAssertEqual(batch.int("succeeded"), 1)
    }

    func testBatchBudgetsIncludeNestedWriteScopes() {
        let dispatcher = CallDispatcher()
        XCTAssertEqual(dispatcher.budget(tool: "bridge_batch", arguments: ["calls": [["tool": "notes_read"]]]), 15)
        XCTAssertEqual(dispatcher.budget(tool: "bridge_batch", arguments: ["calls": [["tool": "notes_create"]]]), 45)
        XCTAssertEqual(dispatcher.budget(tool: "bridge_batch", arguments: ["calls": [["tool": "contacts_delete"]]]), 45)
    }

    func testLoadTracksOverlappingCallsByToken() {
        let first = BridgeLoad.begin(tool: "notes_read", caller: nil)
        let second = BridgeLoad.begin(tool: "calendar_query", caller: nil)
        XCTAssertEqual(BridgeLoad.inFlight?.tool, "notes_read")
        BridgeLoad.end(first, isError: false)
        XCTAssertEqual(BridgeLoad.inFlight?.tool, "calendar_query")
        BridgeLoad.end(second, isError: false)
        XCTAssertNil(BridgeLoad.inFlight)
    }

    func testWarmFrameworksDoNotWaitForNotesAndWarmupIsTracked() {
        let entered = expectation(description: "warm Notes entered")
        let frameworks = expectation(description: "frameworks warmed")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        KeepWarm.pass(notesWork: {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }, frameworkWork: { name in
            // Called once per lane; one of them is enough to prove the order.
            if name == "calendar" { frameworks.fulfill() }
            return name == "calendar"
        }, docsWork: {})
        wait(for: [entered, frameworks], timeout: 1)
        XCTAssertEqual(BridgeQueue.notes.status.string("state"), "busy")
        XCTAssertEqual(BridgeLoad.inFlight?.tool, "keepwarm_notes")
        KeepWarm.pass(notesWork: { XCTFail("overlapping warm-up must be skipped") },
                      frameworkWork: { _ in XCTFail("overlapping warm-up must be skipped"); return false },
                      docsWork: { XCTFail("overlapping warm-up must be skipped") })
        release.signal()
        waitUntil { KeepWarm.last.string("state") == "ok" && BridgeLoad.inFlight == nil }
    }
}
