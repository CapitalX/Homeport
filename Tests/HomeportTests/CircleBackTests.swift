import XCTest
@testable import Homeport

/// Reply follow-up's rules, without chat.db or a model: when to ask, when to close,
/// and that a hostile message can only ever produce a boolean.
final class CircleBackTests: XCTestCase {

    private let now = Date()

    private func thread(lastFromMe: Bool, rowId: Int = 10, hoursAgo: Double = 5) -> MessagesStore.DirectThread {
        MessagesStore.DirectThread(
            chatIdentifier: "+15555550100", handle: "+15555550100",
            messages: [
                .init(rowId: rowId, fromMe: lastFromMe, text: "are we still on for Friday?",
                      date: now.addingTimeInterval(-hoursAgo * 3600)),
                .init(rowId: rowId - 1, fromMe: !lastFromMe, text: "hey",
                      date: now.addingTimeInterval(-(hoursAgo + 1) * 3600))
            ])
    }

    private func entry(rowId: Int, reminder: String? = nil) -> CircleBack.State.Entry {
        .init(lastRowId: rowId, needsReply: reminder != nil, reminderId: reminder, at: "t")
    }

    func testTheirUnansweredMessageIsJudged() {
        XCTAssertEqual(CircleBack.action(for: thread(lastFromMe: false), entry: nil, now: now), .classify)
    }

    func testTooRecentWaits() {
        XCTAssertEqual(CircleBack.action(for: thread(lastFromMe: false, hoursAgo: 0.5), entry: nil, now: now),
                       .skip("too recent"))
    }

    func testSameLastMessageIsNotReJudged() {
        XCTAssertEqual(CircleBack.action(for: thread(lastFromMe: false, rowId: 10),
                                         entry: entry(rowId: 10), now: now),
                       .skip("already decided"))
    }

    func testANewMessageFromThemIsJudgedAgain() {
        XCTAssertEqual(CircleBack.action(for: thread(lastFromMe: false, rowId: 12),
                                         entry: entry(rowId: 10), now: now), .classify)
    }

    func testReplyingClosesAnOpenReminder() {
        XCTAssertEqual(CircleBack.action(for: thread(lastFromMe: true),
                                         entry: entry(rowId: 9, reminder: "R1"), now: now), .resolve)
        XCTAssertEqual(CircleBack.action(for: thread(lastFromMe: true), entry: nil, now: now),
                       .skip("you spoke last"))
    }

    func testVerdictAcceptsOnlyALiteralBoolean() {
        XCTAssertTrue(CircleBack.parseVerdict(#"{"needsReply": true}"#))
        XCTAssertTrue(CircleBack.parseVerdict("```json\n{\"needsReply\": true}\n```"))
        XCTAssertFalse(CircleBack.parseVerdict(#"{"needsReply": false}"#))
        XCTAssertFalse(CircleBack.parseVerdict(#"{"needsReply": "true"}"#), "a string is not a boolean")
        XCTAssertFalse(CircleBack.parseVerdict("Yes, they need a reply."))
        XCTAssertFalse(CircleBack.parseVerdict(#"{"reply": true}"#))
        XCTAssertFalse(CircleBack.parseVerdict(#"{"needsReply": 1}"#))
    }

    func testContactLookupNormalises() {
        let index = ["5555550100": "Alex Example", "alex@example.com": "Alex Example"]
        XCTAssertEqual(CircleBack.lookup("+1 (555) 555-0100", in: index), "Alex Example")
        XCTAssertEqual(CircleBack.lookup("Alex@example.com", in: index), "Alex Example")
        XCTAssertNil(CircleBack.lookup("+15555550199", in: index))
        XCTAssertNil(CircleBack.lookup("72975", in: index), "short codes never match a contact")
    }
}
