import EventKit
import XCTest
@testable import Homeport

/// The model proposes a date; these pin the Swift gate that decides whether to
/// believe it. Pure -- no model call, no TCC grant.
final class DueExtractorTests: XCTestCase {

    private let store = EKEventStore()

    /// Monday 2026-09-28 10:00 local.
    private let now: Date = {
        var c = DateComponents(); c.year = 2026; c.month = 9; c.day = 28; c.hour = 10
        return Calendar.current.date(from: c)!
    }()

    private func day(_ y: Int, _ m: Int, _ d: Int) -> DateComponents {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; return c
    }

    func testAcceptsQuotedDateAndTime() throws {
        let ex = try XCTUnwrap(DueExtractor.validate(
            ["when": "Thursday 3pm", "date": "2026-10-01", "time": "15:00"],
            title: "Call dentist Thursday 3pm", now: now, detected: day(2026, 10, 1)))
        XCTAssertEqual(ex.components?.day, 1)
        XCTAssertEqual(ex.components?.hour, 15)
        XCTAssertNil(ex.priority)
    }

    func testDateOnlyIsAllDay() throws {
        let ex = try XCTUnwrap(DueExtractor.validate(
            ["when": "on the 1st", "date": "2026-10-01"],
            title: "Pay rent on the 1st", now: now, detected: nil))
        XCTAssertNil(ex.components?.hour, "no time stated means an all-day due")
    }

    func testRejectsWordsThatAreNotInTheTitle() {
        XCTAssertNil(DueExtractor.validate(
            ["when": "tomorrow", "date": "2026-09-29"],
            title: "Buy milk", now: now, detected: nil),
            "an invented date must be dropped")
    }

    func testRejectsWhenTheDetectorDisagrees() {
        // The documented failure: "Sunday" resolved to a Friday.
        XCTAssertNil(DueExtractor.validate(
            ["when": "Sunday", "date": "2026-10-02"],
            title: "Church bake sale Sunday", now: now, detected: day(2026, 10, 4)))
    }

    func testRejectsPastAndFarFutureDates() {
        XCTAssertNil(DueExtractor.validate(
            ["when": "Friday", "date": "2026-09-25"],
            title: "Send report Friday", now: now, detected: nil))
        XCTAssertNil(DueExtractor.validate(
            ["when": "in 2028", "date": "2028-01-01"],
            title: "Renew passport in 2028", now: now, detected: nil))
    }

    func testPriorityNeedsTheTitlesOwnWords() throws {
        XCTAssertNil(DueExtractor.validate(["priority": "high"], title: "Buy milk",
                                           now: now, detected: nil),
                     "the model may not invent urgency")
        let ex = try XCTUnwrap(DueExtractor.validate(["priority": "high"],
                                                     title: "Renew car registration ASAP",
                                                     now: now, detected: nil))
        XCTAssertEqual(ex.priority, 1)
        XCTAssertNil(ex.components)
    }

    func testNothingStatedIsNil() {
        XCTAssertNil(DueExtractor.validate(["when": NSNull(), "date": NSNull()],
                                           title: "Buy milk", now: now, detected: nil))
    }

    // MARK: - Applying

    func testApplyNeverOverridesTheUser() {
        let r = EKReminder(eventStore: store)
        r.title = "Call dentist Thursday 3pm"
        r.dueDateComponents = day(2026, 12, 25)
        r.priority = 5
        var comps = day(2026, 10, 1); comps.hour = 15; comps.minute = 0
        let written = DueExtractor.apply(.init(components: comps, priority: 1, when: "Thursday 3pm"), to: r)
        XCTAssertNil(written.dueSetTo); XCTAssertNil(written.prioritySetTo)
        XCTAssertEqual(r.dueDateComponents?.month, 12)
        XCTAssertEqual(r.priority, 5)
    }

    /// The claim string must equal what reconcile reads back, or the next pass
    /// would mistake our own all-day due for a user reschedule and pin it.
    func testClaimRoundTripsThroughReconcile() {
        let r = EKReminder(eventStore: store)
        r.title = "Pay rent on the 1st"
        let cal = EKCalendar(for: .reminder, eventStore: store); cal.title = "Personal"; r.calendar = cal
        let written = DueExtractor.apply(.init(components: day(2026, 10, 1), priority: nil, when: "on the 1st"), to: r)
        XCTAssertNotNil(written.dueSetTo)

        var state = OrganizerState()
        state.claims[r.calendarItemIdentifier] = .init(
            routedTo: "Personal", dueSetTo: written.dueSetTo,
            titleHash: OrganizerState.hash("Pay rent on the 1st"), at: "now")
        XCTAssertTrue(state.reconcile(against: [r]).isEmpty, "our own write must not look like an edit")

        r.dueDateComponents = day(2026, 10, 3)
        XCTAssertEqual(state.reconcile(against: [r]).first?.kind, "schedule")
        XCTAssertTrue(state.isPinned(r.calendarItemIdentifier))
    }

    func testChangedPriorityPins() {
        let r = EKReminder(eventStore: store)
        r.title = "Renew car registration ASAP"
        let cal = EKCalendar(for: .reminder, eventStore: store); cal.title = "Personal"; r.calendar = cal
        r.priority = 5   // user lowered it from our 1
        var state = OrganizerState()
        state.claims[r.calendarItemIdentifier] = .init(
            routedTo: "Personal", prioritySetTo: 1,
            titleHash: OrganizerState.hash(r.title), at: "now")
        XCTAssertEqual(state.reconcile(against: [r]).first?.kind, "priority")
        XCTAssertTrue(state.isPinned(r.calendarItemIdentifier))
    }
}
