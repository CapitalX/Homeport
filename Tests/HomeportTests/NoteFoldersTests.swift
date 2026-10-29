import XCTest
@testable import Homeport

/// The folder tree and the organize guards. Pure: no Notes.app.
final class NoteFoldersTests: XCTestCase {

    private func row(_ id: String, _ name: String, _ parent: String? = nil, account: String = "iCloud") -> NoteFolders.Row {
        NoteFolders.Row(account: account, id: id, name: name, parentId: parent, noteCount: nil)
    }

    func testPathsFollowParents() {
        let tree = NoteFolders.build([row("f", "Projects"), row("s", "Ideas", "f"), row("b", "Books", "f")])
        XCTAssertEqual(tree.map(\.path), ["Projects", "Projects/Ideas", "Projects/Books"])
    }

    /// Notes may list a nested folder at the account level too. The copy that
    /// knows its parent must win, in either arrival order.
    func testFlattenedDuplicateKeepsTheParentedRow() {
        let a = NoteFolders.build([row("f", "Projects"), row("s", "Ideas"), row("s", "Ideas", "f")])
        let b = NoteFolders.build([row("f", "Projects"), row("s", "Ideas", "f"), row("s", "Ideas")])
        XCTAssertEqual(a.map(\.path), ["Projects", "Projects/Ideas"])
        XCTAssertEqual(b.map(\.path), ["Projects", "Projects/Ideas"])
    }

    func testResolveByPathAndByUniqueName() throws {
        let tree = NoteFolders.build([row("f", "Projects"), row("s", "Ideas", "f")])
        XCTAssertEqual(try NoteFolders.resolve("Projects/Ideas", account: nil, in: tree).id, "s")
        XCTAssertEqual(try NoteFolders.resolve("Ideas", account: nil, in: tree).id, "s")
        XCTAssertEqual(try NoteFolders.resolve("/Projects/Ideas/", account: nil, in: tree).id, "s")
    }

    func testAmbiguousNameListsPaths() {
        let tree = NoteFolders.build([row("c", "Creative"), row("b1", "Books", "c"),
                                      row("f", "Projects"), row("b2", "Books", "f")])
        XCTAssertThrowsError(try NoteFolders.resolve("Books", account: nil, in: tree)) { error in
            let message = (error as? ToolError)?.message ?? ""
            XCTAssertTrue(message.contains("Creative/Books"))
            XCTAssertTrue(message.contains("Projects/Books"))
        }
        XCTAssertEqual(try? NoteFolders.resolve("Projects/Books", account: nil, in: tree).id, "b2")
    }

    func testBareNameCannotSilentlyPreferARootFolder() {
        let tree = NoteFolders.build([row("a", "Ideas"), row("b", "Projects"), row("c", "Ideas", "b")])
        XCTAssertThrowsError(try NoteFolders.resolve("Ideas", account: nil, in: tree))
        XCTAssertEqual(try NoteFolders.resolve("Projects/Ideas", account: nil, in: tree).id, "c")
        XCTAssertEqual(try NoteFolders.resolve("a", account: nil, in: tree).id, "a")
    }

    func testMissingFolderSuggestsNearMatches() {
        let tree = NoteFolders.build([row("f", "Projects"), row("s", "Ideas", "f")])
        XCTAssertThrowsError(try NoteFolders.resolve("Idea", account: nil, in: tree)) { error in
            XCTAssertTrue(((error as? ToolError)?.message ?? "").contains("Projects/Ideas"))
        }
    }

    func testEmptyPathPartsAreRejected() {
        XCTAssertThrowsError(try NoteFolders.components("Projects//Ideas"))
        XCTAssertEqual(try NoteFolders.components("Projects / Ideas"), ["Projects", "Ideas"])
    }

    func testBlockedAndRecentlyDeletedAreOffLimitsAtAnyDepth() {
        XCTAssertTrue(NotesOrganize.isOffLimits(path: "Private", blocked: ["Private"]))
        XCTAssertTrue(NotesOrganize.isOffLimits(path: "Work/Private", blocked: ["Private"]))
        XCTAssertTrue(NotesOrganize.isOffLimits(path: "Recently Deleted", blocked: []))
        XCTAssertFalse(NotesOrganize.isOffLimits(path: "Work/Privateish", blocked: ["Private"]))
    }

    /// Errors from the organize tools name folders in new argument keys and
    /// inside `moves[]`; the scrubber must see all of them.
    func testScrubberSeesOrganizeArguments() {
        func scrub(_ tool: String, _ args: JSONObject, protected: Set<String> = []) -> String {
            NoteGuard.scrubError(tool: tool, args: args, message: "boom",
                                 blockedFolders: ["Private"], isProtectedId: { protected.contains($0) })
        }
        XCTAssertEqual(scrub("notes_move", ["ids": ["a"], "to": "Work/Private"]), NoteGuard.withheldError)
        XCTAssertEqual(scrub("notes_move", ["moves": [["fromFolder": "Private", "to": "X"]]]), NoteGuard.withheldError)
        XCTAssertEqual(scrub("notes_move", ["ids": ["n1"], "to": "X"], protected: ["n1"]), NoteGuard.withheldError)
        XCTAssertEqual(scrub("notes_folder", ["action": "move", "folder": "A", "parent": "Private"]), NoteGuard.withheldError)
        XCTAssertEqual(scrub("notes_folder", ["action": "create", "paths": ["A", "Private/B"]]), NoteGuard.withheldError)
        XCTAssertEqual(scrub("notes_move", ["ids": ["a"], "to": "Work"]), "boom")
    }

    func testMoveEntryKeysMatchTheToolSchema() {
        // Every per-entry key must also be a top-level single-move argument,
        // so the two forms never drift apart.
        let tool = NotesOrganizeTools.all.first { $0.name == "notes_move" }!
        let props = Set(((tool.inputSchema["properties"] as? JSONObject) ?? [:]).keys)
        XCTAssertTrue(NotesOrganizeTools.moveEntryKeys.isSubset(of: props))
    }
}
