import XCTest
@testable import Homeport

final class ProtectedNotesCacheTests: XCTestCase {
    func testBackgroundEnumerationNeverBlocksCallerAndUnknownIDsFailClosed() {
        let entered = expectation(description: "background refresh entered")
        let release = DispatchSemaphore(value: 0)
        let cache = ProtectedNotesCache { _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return ["private-id"]
        }
        cache.refresh(blocked: ["Private"])
        wait(for: [entered], timeout: 1)
        let start = Date()
        XCTAssertTrue(cache.isProtected(id: "unknown-id", blocked: ["Private"]))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
        cache.register(id: "new-private-id")
        XCTAssertTrue(cache.isProtected(id: "new-private-id", blocked: ["Private"]))
        release.signal()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !cache.isProtected(id: "public-id", blocked: ["Private"])
        }, object: nil)
        wait(for: [ready], timeout: 2)
        XCTAssertTrue(cache.isProtected(id: "private-id", blocked: ["Private"]))
        XCTAssertTrue(cache.isProtected(id: "new-private-id", blocked: ["Private"]))
    }

    func testFailedEnumerationIsClosedAndDoesNotRetryOnEveryCall() {
        let loaded = expectation(description: "one failed refresh")
        loaded.assertForOverFulfill = true
        let cache = ProtectedNotesCache { _ in
            loaded.fulfill()
            return nil
        }
        cache.refresh(blocked: ["Private"])
        wait(for: [loaded], timeout: 1)
        for _ in 0..<100 {
            XCTAssertTrue(cache.isProtected(id: "any-id", blocked: ["Private"]))
        }
        XCTAssertFalse(cache.isProtected(id: "any-id", blocked: []))
    }

    func testChangedPolicyFailsClosedDuringRefreshAndRetainsHistoricalIDs() {
        let entered = expectation(description: "new policy refresh")
        let release = DispatchSemaphore(value: 0)
        let cache = ProtectedNotesCache { folders in
            if folders == ["New"] {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 3)
                return ["new-id"]
            }
            return ["old-id"]
        }
        cache.refresh(blocked: ["Old"])
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !cache.isProtected(id: "public-id", blocked: ["Old"])
        }, object: nil)
        wait(for: [ready], timeout: 2)
        XCTAssertTrue(cache.isProtected(id: "unknown-id", blocked: ["New"]))
        wait(for: [entered], timeout: 1)
        XCTAssertTrue(cache.isProtected(id: "public-id", blocked: ["New"]))
        release.signal()
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !cache.isProtected(id: "public-id", blocked: ["New"])
        }, object: nil)
        wait(for: [updated], timeout: 2)
        XCTAssertTrue(cache.isProtected(id: "old-id", blocked: ["New"]))
        XCTAssertTrue(cache.isProtected(id: "new-id", blocked: ["New"]))
    }
    func testExpiryDeniesWhileRefreshingAndRetainsMovedIDs() {
        let clock = TestClock()
        let secondLoad = expectation(description: "expired cache reload")
        let release = DispatchSemaphore(value: 0)
        let cache = ProtectedNotesCache(ttl: 60, now: { clock.now }) { _ in
            if clock.now.timeIntervalSince1970 >= 60 {
                secondLoad.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return [] // The note moved out of the blocked folder.
            }
            return ["moved-id"]
        }
        cache.refresh(blocked: ["Private"])
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !cache.isProtected(id: "public", blocked: ["Private"])
        }, object: nil)
        wait(for: [ready], timeout: 2)
        cache.register(id: "created-id")
        clock.advance(60)
        XCTAssertTrue(cache.isProtected(id: "public", blocked: ["Private"]))
        wait(for: [secondLoad], timeout: 1)
        XCTAssertTrue(cache.isProtected(id: "public", blocked: ["Private"]))
        release.signal()
        let refreshed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !cache.isProtected(id: "public", blocked: ["Private"])
        }, object: nil)
        wait(for: [refreshed], timeout: 2)
        XCTAssertTrue(cache.isProtected(id: "moved-id", blocked: ["Private"]))
        XCTAssertTrue(cache.isProtected(id: "created-id", blocked: ["Private"]))
    }

    func testFolderMatchingUsesWholePathsAndComponents() {
        for folder in ["Private", "Private/Child", "Work/Private/Child"] {
            XCTAssertTrue(NoteGuard.matches(folder: folder, blocked: ["Private"]))
        }
        for folder in ["Work/Private", "Work/Private/Child"] {
            XCTAssertTrue(NoteGuard.matches(folder: folder, blocked: ["Work/Private"]))
        }
        for folder in ["Privateish", "Work/Privateish", "Other/Work/Private", "Private"] {
            XCTAssertFalse(NoteGuard.matches(folder: folder, blocked: ["Work/Private"]))
        }
        XCTAssertFalse(NoteGuard.matches(folder: "private", blocked: ["Private"]))
        XCTAssertFalse(NoteGuard.matches(folder: "Private", blocked: []))
    }

    private final class TestClock {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 0)
        var now: Date { lock.lock(); defer { lock.unlock() }; return date }
        func advance(_ seconds: TimeInterval) {
            lock.lock(); defer { lock.unlock() }; date.addTimeInterval(seconds)
        }
    }

}
