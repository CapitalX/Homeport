import XCTest
@testable import Homeport

final class LiveParityTests: XCTestCase {
    func testReplyStateFirstSaveReplacementAndMalformedState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        XCTAssertTrue(try CircleBack.State.load(from: url).threads.isEmpty)
        var state = CircleBack.State()
        state.threads["thread"] = .init(lastRowId: 42, needsReply: true, reminderId: "reminder", at: "today")
        try state.save(to: url)
        XCTAssertEqual(try CircleBack.State.load(from: url).threads["thread"]?.reminderId, "reminder")
        state.threads = [:]
        try state.save(to: url)
        XCTAssertTrue(try CircleBack.State.load(from: url).threads.isEmpty)
        try Data("broken".utf8).write(to: url)
        XCTAssertThrowsError(try CircleBack.State.load(from: url))
    }

    func testOrganizerFirstSaveAndOldClaimsDecode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let json = #"{"claims":{"r":{"routedTo":"Tasks","markedLowPriority":false,"titleHash":"123","at":"today","pinned":false}},"corrections":[]}"#
        let state = try JSONDecoder().decode(OrganizerState.self, from: Data(json.utf8))
        XCTAssertNil(state.claims["r"]?.prioritySetTo)
        try state.save(to: url)
        try state.save(to: url)
        XCTAssertEqual(try JSONDecoder().decode(OrganizerState.self, from: Data(contentsOf: url)).claims.count, 1)
    }

    func testReplyDestinationMustBeConfiguredAndToolIsGuarded() throws {
        XCTAssertThrowsError(try CircleBack.Config.parse(Data("{}".utf8)))
        XCTAssertThrowsError(try CircleBack.Config.parse(Data(#"{"remindersList":" "}"#.utf8)))
        XCTAssertEqual(try CircleBack.Config.parse(Data(#"{"remindersList":"Follow Ups"}"#.utf8)).remindersList, "Follow Ups")
        XCTAssertEqual(Auth.requiredScope(forTool: "messages_needs_reply"), .write)
        XCTAssertEqual(Untrusted.toolTrust["messages_needs_reply"], .untrusted)
        let audit = AuditLog.detail(tool: "messages_needs_reply", args: ["dryRun": true, "seed": false, "text": "private"])
        XCTAssertEqual(Set(audit.keys), ["dryRun", "seed"])
    }

    func testMoveAliasesAndNestedValidation() throws {
        let result = try NotesOrganizeTools.moveArguments(["noteId": "a", "folder": "Ideas"])
        XCTAssertTrue(result.legacy)
        XCTAssertEqual(result.values.string("id"), "a")
        XCTAssertEqual(result.values.string("to"), "Ideas")
        XCTAssertThrowsError(try NotesOrganizeTools.moveArguments(["noteId": "a", "folder": "Ideas", "ids": ["b"]]))
        XCTAssertThrowsError(try NotesOrganizeTools.validateMoveEntry(["ids": [1], "to": "Ideas"]))
        XCTAssertThrowsError(try NotesOrganizeTools.validateMoveEntry(["ids": ["a"], "typo": true]))
        XCTAssertNoThrow(try NotesOrganizeTools.validateMoveEntry(["ids": ["a"], "to": "Ideas"]))
        let tools = NotesTools.all
        let move = try XCTUnwrap(tools.first { $0.name == "notes_move" })
        XCTAssertNotNil(move.inputSchema.object("properties")?["noteId"])
        XCTAssertNotNil(move.inputSchema.object("properties")?["folder"])
    }

    func testRoutingDefaultsAndExclusions() throws {
        let defaults = try Router.Config.parse(Data("{}".utf8))
        XCTAssertEqual(defaults.captureList, "Inbox")
        XCTAssertTrue(defaults.excludeLists.isEmpty)
        let custom = try Router.Config.parse(Data(#"{"captureList":"Capture","excludeLists":["Reference"]}"#.utf8))
        XCTAssertEqual(custom.captureList, "Capture")
        XCTAssertEqual(custom.excludeLists, ["Reference"])
    }

    func testConfiguredMetadataFallbackIsOptionalAndDoesNotOverrideWindow() throws {
        let fallback = try XCTUnwrap(Categories.parseOne(["name": "idea", "metadataFallbackConfidence": 0.5]))
        let date = Date()
        XCTAssertEqual(RecordingClassifier.fromMetadata(date: date, duration: 3600,
            isQuickTimeAudio: false, definitions: [fallback]).0.rawValue, "idea")
        XCTAssertEqual(RecordingClassifier.fromMetadata(date: date, duration: 3600,
            isQuickTimeAudio: false, definitions: []).0, .unknown)
        let window = try XCTUnwrap(Categories.parseOne(["name": "meeting", "window": [
            "weekdays": [1, 2, 3, 4, 5, 6, 7], "startMinute": 0, "endMinute": 1440]]))
        XCTAssertEqual(RecordingClassifier.fromMetadata(date: date, duration: 3600,
            isQuickTimeAudio: false, definitions: [fallback, window]).0.rawValue, "meeting")
    }

    func testObserverRetriesOutagesAndBadAnswersWithoutLosingWork() {
        let observer = ReminderObserver(captureList: "Capture")
        let now = Date(timeIntervalSince1970: 1000)
        observer.enterOutage("synthetic outage", now: now)
        XCTAssertTrue(observer.inOutageBackoff(now: now.addingTimeInterval(29)))
        XCTAssertFalse(observer.inOutageBackoff(now: now.addingTimeInterval(30)))
        observer.enterOutage("synthetic outage", now: now)
        XCTAssertTrue(observer.inOutageBackoff(now: now.addingTimeInterval(59)))
        observer.leaveOutage()
        XCTAssertFalse(observer.inOutageBackoff(now: now))
        observer.markFailed("id", title: "original", now: now)
        XCTAssertTrue(observer.recentlyFailed("id", title: "original", now: now))
        XCTAssertFalse(observer.recentlyFailed("id", title: "edited", now: now))
        XCTAssertFalse(observer.recentlyFailed("id", title: "original", now: now.addingTimeInterval(1800)))
    }

    func testSummaryRepeatedReductionIsBoundedAndUsesConfiguredBudget() throws {
        let budget = LocalLLM.Budget(chunkWords: 20, overlapWords: 2, singlePassLimit: 25,
                                     mapTokens: 10, reduceTokens: 30)
        var mapCalls = 0, finalCalls = 0
        let result = try Summarizer.summarize(transcript: String(repeating: "word ", count: 30),
            category: .unknown, budget: budget) { _, prompt, tokens in
                if tokens == budget.mapTokens {
                    mapCalls += 1
                    return String(repeating: "uncondensed ", count: 20)
                }
                finalCalls += 1
                XCTAssertEqual(tokens, budget.reduceTokens)
                XCTAssertTrue(prompt.contains("TRANSCRIPT:"))
                return #"{"title":"Summary"}"#
            }
        XCTAssertGreaterThan(mapCalls, 2, "oversized intermediate notes require more than one round")
        XCTAssertLessThan(mapCalls, 20, "an unhelpful model must not cause an endless loop")
        XCTAssertEqual(finalCalls, 1)
        XCTAssertEqual(result.int("_chunks"), 2)
    }

    func testSummaryChunksRespectEveryBudgetAndKeepOverlap() {
        for budget in [LocalLLM.Budget.http, .large, .onDevice] {
            let words = (0..<(budget.chunkWords * 2 + 3)).map(String.init)
            let chunks = Summarizer.chunk(words, budget: budget)
            XCTAssertTrue(chunks.allSatisfy { $0.count <= budget.chunkWords })
            XCTAssertEqual(chunks.first?.first, "0")
            XCTAssertEqual(chunks.last?.last, words.last)
            XCTAssertEqual(Array(chunks[0].suffix(budget.overlapWords)), Array(chunks[1].prefix(budget.overlapWords)))
        }
    }
}
