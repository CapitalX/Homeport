import XCTest
@testable import Homeport

/// Errors are the path the result filter cannot see, so the scrubbing decision
/// gets its own coverage. Pure: no policy file, no Notes.app.
final class NoteGuardErrorTests: XCTestCase {

    private let hidden = ["Private"]
    private func scrub(_ tool: String, _ args: JSONObject, _ message: String,
                       hiddenIds: Set<String> = []) -> String {
        NoteGuard.scrubError(tool: tool, args: args, message: message,
                             hiddenFolders: hidden, isHiddenId: { hiddenIds.contains($0) })
    }

    func testErrorNamingAHiddenFolderBecomesNotFound() {
        // The original leak: an untargeted query whose error lists folder names.
        let out = scrub("notes_query", [:], "No folder named Foo. Folders: Ideas, Private, Work")
        XCTAssertEqual(out, NoteGuard.notFoundError)
    }

    func testErrorForACallTargetingAHiddenFolderBecomesNotFound() {
        let out = scrub("notes_append", ["folder": "Private", "title": "x"],
                        "Can't get note \"Something revealing\"")
        XCTAssertEqual(out, NoteGuard.notFoundError)
    }

    func testErrorForAHiddenNoteIdBecomesNotFound() {
        XCTAssertEqual(scrub("notes_read", ["id": "n1"], "Can't get note \"Secret\"", hiddenIds: ["n1"]),
                       NoteGuard.notFoundError)
        XCTAssertEqual(scrub("notes_append", ["noteId": "n1"], "timed out", hiddenIds: ["n1"]),
                       NoteGuard.notFoundError)
    }

    /// The replacement must read like an ordinary miss, never like a refusal:
    /// a hidden folder is not supposed to exist.
    func testNotFoundTextAdmitsNoPolicy() {
        for word in ["hidden", "blocked", "policy", "Private", "withheld"] {
            XCTAssertFalse(NoteGuard.notFoundError.localizedCaseInsensitiveContains(word), word)
        }
    }

    func testUnrelatedNotesErrorPassesThrough() {
        let message = "No folder named Foo."
        XCTAssertEqual(scrub("notes_query", ["folder": "Foo"], message), message)
        XCTAssertEqual(scrub("notes_read", ["id": "n2"], message, hiddenIds: ["n1"]), message)
    }

    /// Only Notes-touching tools are scrubbed; a calendar error that happens to
    /// contain the word is not about a note.
    func testNonNotesToolsAreUntouched() {
        let message = "Calendar Private not found"
        XCTAssertEqual(scrub("calendar_query", ["calendar": "Private"], message), message)
    }

    func testCreateIntoAHiddenFolderIsScrubbed() {
        XCTAssertEqual(scrub("notes_create", ["id": "r1", "folder": "Private"], "boom"),
                       NoteGuard.notFoundError)
    }

    func testNoHiddenFoldersMeansNoScrubbing() {
        let message = "Folders: Private"
        XCTAssertEqual(NoteGuard.scrubError(tool: "notes_query", args: [:], message: message,
                                            hiddenFolders: [], isHiddenId: { _ in true }),
                       message)
    }
}
