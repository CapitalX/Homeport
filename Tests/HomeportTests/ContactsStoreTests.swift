import Contacts
import XCTest
@testable import Homeport

final class ContactsStoreTests: XCTestCase {
    private final class Fixture {
        var time = Date(timeIntervalSince1970: 0)
        var loads = 0
        var duringLoad: (() -> Void)?
        lazy var cache = ContactsStore(now: { [unowned self] in self.time }, loadContacts: { [unowned self] _ in
            self.loads += 1
            self.duringLoad?()
            return []
        })

        func read(at seconds: TimeInterval) throws -> [CNContact] {
            time = Date(timeIntervalSince1970: seconds)
            return try cache.allContacts()
        }
    }

    func testCacheSurvivesQuietMinuteAndExpiresAtTenMinutes() throws {
        let f = Fixture()
        _ = try f.read(at: 0)
        _ = try f.read(at: 61)
        _ = try f.read(at: 599)
        XCTAssertEqual(f.loads, 1)
        _ = try f.read(at: 600)
        XCTAssertEqual(f.loads, 2)
    }

    func testEchoKeepsLocalWriteUntilWindowEndsThenReloads() throws {
        let f = Fixture()
        _ = try f.read(at: 0)
        f.time = Date(timeIntervalSince1970: 10)
        let contact = CNMutableContact()
        contact.givenName = "Example"
        f.cache.recordLocalWrite(updated: contact)
        f.cache.externalChange()

        XCTAssertEqual(try f.read(at: 11).map(\.givenName), ["Example"])
        XCTAssertEqual(f.loads, 1)
        XCTAssertTrue(try f.read(at: 12).isEmpty)
        XCTAssertEqual(f.loads, 2)
        _ = try f.read(at: 73)
        XCTAssertEqual(f.loads, 2)
    }

    func testChangeOutsideEchoWindowInvalidatesImmediately() throws {
        let f = Fixture()
        _ = try f.read(at: 0)
        f.cache.externalChange()
        _ = try f.read(at: 1)
        XCTAssertEqual(f.loads, 2)

        f.cache.recordLocalWrite()
        f.time = Date(timeIntervalSince1970: 3)
        f.cache.externalChange()
        _ = try f.read(at: 3)
        XCTAssertEqual(f.loads, 3)
    }

    func testLaterWritesAndEchoesCannotPostponePendingExpiry() throws {
        let f = Fixture()
        _ = try f.read(at: 0)
        f.cache.recordLocalWrite()
        f.cache.externalChange()
        f.time = Date(timeIntervalSince1970: 1)
        f.cache.recordLocalWrite()
        f.cache.externalChange()
        _ = try f.read(at: 2)
        XCTAssertEqual(f.loads, 2)
    }

    func testEchoCannotExtendTTLOrRestoreInvalidatedCache() throws {
        let f = Fixture()
        _ = try f.read(at: 0)
        f.time = Date(timeIntervalSince1970: 599)
        f.cache.recordLocalWrite()
        f.cache.externalChange()
        _ = try f.read(at: 600)
        XCTAssertEqual(f.loads, 2)

        f.cache.invalidateContacts()
        f.cache.externalChange()
        _ = try f.read(at: 600)
        XCTAssertEqual(f.loads, 3)
    }

    func testEchoDuringEnumerationCannotBeOverwrittenByRefill() throws {
        let f = Fixture()
        _ = try f.read(at: 0)
        f.duringLoad = {
            f.cache.recordLocalWrite()
            f.cache.externalChange()
        }
        _ = try f.read(at: 600)
        f.duringLoad = nil
        _ = try f.read(at: 602)
        XCTAssertEqual(f.loads, 3)
    }
}
