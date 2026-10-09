import EventKit
import XCTest
@testable import Homeport

/// The auto-route poll skips its full pass while the capture list is
/// unchanged; these pin down what "unchanged" means. No Reminders access is
/// needed: the reminders are built in memory and never saved.
final class ReminderFetchTests: XCTestCase {

    private let store = EKEventStore()

    private func reminder(_ title: String, done: Bool = false) -> EKReminder {
        let r = EKReminder(eventStore: store)
        r.title = title
        r.isCompleted = done
        return r
    }

    func testSignatureIgnoresOrderAndCompletedItems() {
        let a = reminder("milk"), b = reminder("call mum"), done = reminder("old", done: true)
        XCTAssertEqual(ReminderObserver.captureSignature([a, b]),
                       ReminderObserver.captureSignature([b, done, a]))
    }

    func testSignatureChangesOnNewItemOrRetitle() {
        let a = reminder("milk"), b = reminder("call mum")
        let before = ReminderObserver.captureSignature([a])
        XCTAssertNotEqual(before, ReminderObserver.captureSignature([a, b]), "new capture")
        a.title = "oat milk"
        XCTAssertNotEqual(before, ReminderObserver.captureSignature([a]), "retitled")
        XCTAssertEqual(ReminderObserver.captureSignature([]), "", "empty list")
    }
}
