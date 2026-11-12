import XCTest
import SQLite3
@testable import Homeport

/// The read side of groups/sections/tags/subtasks, against a synthetic store
/// using the Reminders database's column names. The ReminderKit write side
/// needs a Reminders grant and an iCloud account, so it is exercised live.
final class RemindersStructureTests: XCTestCase {
    private let list = "AAAAAAAA-0000-0000-0000-000000000001"
    private let group = "AAAAAAAA-0000-0000-0000-000000000002"
    private let section = "BBBBBBBB-0000-0000-0000-000000000001"
    private let parent = "CCCCCCCC-0000-0000-0000-000000000001"
    private let child = "CCCCCCCC-0000-0000-0000-000000000002"
    private let other = "CCCCCCCC-0000-0000-0000-000000000003"

    private func fixture(memberships: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hp-rem-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Data-test.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE ZREMCDBASELIST (Z_PK INTEGER, ZCKIDENTIFIER VARCHAR, ZNAME VARCHAR, ZISGROUP INTEGER,
                ZPARENTLIST INTEGER, ZMARKEDFORDELETION INTEGER, ZSMARTLISTTYPE VARCHAR,
                ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA BLOB);
            CREATE TABLE ZREMCDBASESECTION (Z_PK INTEGER, ZCKIDENTIFIER VARCHAR, ZDISPLAYNAME VARCHAR, ZLIST INTEGER,
                ZMARKEDFORDELETION INTEGER);
            CREATE TABLE ZREMCDREMINDER (Z_PK INTEGER, ZCKIDENTIFIER VARCHAR, ZPARENTREMINDER INTEGER, ZLIST INTEGER,
                ZMARKEDFORDELETION INTEGER);
            CREATE TABLE ZREMCDOBJECT (Z_PK INTEGER, ZREMINDER3 INTEGER, ZREMINDER4 INTEGER, ZHASHTAGLABEL INTEGER,
                ZMARKEDFORDELETION INTEGER);
            CREATE TABLE ZREMCDHASHTAGLABEL (Z_PK INTEGER, ZNAME VARCHAR);
            INSERT INTO ZREMCDBASELIST VALUES (1, '\(list)', 'Errands', 0, 2, 0, NULL, '\(memberships)');
            INSERT INTO ZREMCDBASELIST VALUES (2, '\(group)', 'Home', 1, NULL, 0, NULL, NULL);
            INSERT INTO ZREMCDBASELIST VALUES (3, 'DDDDDDDD-0000-0000-0000-000000000009', 'Flagged', 0, NULL, 0, 'flagged', NULL);
            INSERT INTO ZREMCDBASESECTION VALUES (1, '\(section)', 'Hardware store', 1, 0);
            INSERT INTO ZREMCDBASESECTION VALUES (2, 'BBBBBBBB-0000-0000-0000-000000000002', 'Gone', 1, 1);
            INSERT INTO ZREMCDREMINDER VALUES (10, '\(parent)', NULL, 1, 0);
            INSERT INTO ZREMCDREMINDER VALUES (11, '\(child)', 10, 1, 0);
            INSERT INTO ZREMCDREMINDER VALUES (12, '\(other)', NULL, 1, 0);
            INSERT INTO ZREMCDHASHTAGLABEL VALUES (1, 'errands'), (2, 'weekend');
            INSERT INTO ZREMCDOBJECT VALUES (1, 10, NULL, 1, 0), (2, 10, NULL, 2, 0), (3, 12, NULL, 2, 1),
                (4, NULL, 10, NULL, 0);
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        return url
    }

    private func membership(_ member: String, _ group: String, _ date: Double, obsolete: Bool = false) -> String {
        "{\"memberID\":\"\(member)\",\"groupID\":\"\(group)\",\"modifiedOn\":\(date),\"isObsolete\":\(obsolete)}"
    }

    func testSnapshotReadsGroupsSectionsTagsAndSubtasks() throws {
        let json = "{\"minimumSupportedVersion\":20230430,\"memberships\":[\(membership(parent, section, 5))]}"
        let snap = try RemindersDatabase.read(fixture(memberships: json))

        XCTAssertEqual(snap.groups.map(\.name), ["Home"], "a smart list is not a group")
        XCTAssertEqual(snap.group(forList: list)?.name, "Home")
        XCTAssertEqual(snap.sections(inList: list).map(\.name), ["Hardware store"], "deleted sections are hidden")

        let p = try XCTUnwrap(snap.info(parent))
        XCTAssertEqual(p.tags, ["errands", "weekend"])
        XCTAssertEqual(p.sectionId, section)
        XCTAssertEqual(p.subtaskCount, 1)
        XCTAssertEqual(snap.info(child.lowercased())?.parentId, parent, "lookups ignore case")
        XCTAssertEqual(snap.info(other)?.tags, [], "a deleted tag row is ignored")
    }

    func testNewestMembershipWinsAndObsoleteMeansNoSection() {
        let data = Data("""
            {"memberships":[\(membership(parent, section, 1)),\(membership(parent, section, 2, obsolete: true)),
            \(membership(child, "x", 1)),\(membership(child, section, 3))]}
            """.utf8)
        let resolved = RemindersDatabase.effectiveMemberships(data)
        XCTAssertNil(resolved[parent])
        XCTAssertEqual(resolved[child], section)
        XCTAssertEqual(RemindersDatabase.effectiveMemberships(Data("not json".utf8)), [:])
    }

    func testResolveRefusesAmbiguousNames() throws {
        var snap = RemindersDatabase.Snapshot()
        snap.groups = [.init(id: "G1", name: "Home"), .init(id: "G2", name: "home")]
        XCTAssertThrowsError(try snap.resolveGroup("Home"))
        XCTAssertEqual(try snap.resolveGroup("g2")?.name, "home")
        XCTAssertNil(try snap.resolveGroup("Work"))
    }

    func testTagValidation() throws {
        XCTAssertEqual(try ReminderStructure.tagList(["tags": ["#Errands", "errands", "weekend"]], "tags"),
                       ["Errands", "weekend"])
        XCTAssertThrowsError(try ReminderStructure.tagList(["tags": ["two words"]], "tags"))
        XCTAssertThrowsError(try ReminderStructure.tagList(["tags": "errands"], "tags"))
        XCTAssertNil(try ReminderStructure.tagList([:], "tags"))
    }

    func testStructureFieldsAreAdvertised() throws {
        func properties(_ name: String) throws -> JSONObject {
            try XCTUnwrap(ReminderTools.all.first { $0.name == name }?.inputSchema.object("properties"))
        }
        for field in ["tags", "section", "parentId"] { XCTAssertNotNil(try properties("reminders_create")[field]) }
        for field in ReminderStructure.reminderFields { XCTAssertNotNil(try properties("reminders_update")[field]) }
        for field in ["tag", "section", "modifiedBefore"] { XCTAssertNotNil(try properties("reminders_query")[field]) }
    }
}
