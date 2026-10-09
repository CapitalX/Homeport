import XCTest
@testable import Homeport

/// Notes does the matching (`whose`), so the search never reads every note's
/// body one Apple Event at a time.
final class NotesSearchTests: XCTestCase {

    func testNoQueryVisitsNotesUpToTheLimit() {
        XCTAssertEqual(NotesStore.noteSelector(query: nil, searchBody: true), "notes of f")
        XCTAssertEqual(NotesStore.noteSelector(query: "", searchBody: false), "notes of f")
    }

    func testTitleSearchIsFilteredByNotes() {
        XCTAssertEqual(NotesStore.noteSelector(query: "milk", searchBody: false),
                       "notes of f whose name contains \"milk\"")
    }

    /// Body search used to read `plaintext` of every note and test it in the
    /// script; now Notes filters, matching the title too as before.
    func testBodySearchIsFilteredByNotesAndStillMatchesTitles() {
        XCTAssertEqual(NotesStore.noteSelector(query: "milk", searchBody: true),
                       "notes of f whose (name contains \"milk\") or (plaintext contains \"milk\")")
    }

    func testQueryIsQuoted() {
        let s = NotesStore.noteSelector(query: "say \"hi\"", searchBody: true)
        XCTAssertTrue(s.contains("\"say \\\"hi\\\"\""), s)
    }
}
