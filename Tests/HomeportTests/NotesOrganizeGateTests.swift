import XCTest
@testable import Homeport

final class NotesOrganizeGateTests: XCTestCase {
    private func folder(_ path: String) -> NoteFolder {
        NoteFolder(id: path, name: String(path.split(separator: "/").last!), account: "Cloud",
                   parentId: path.contains("/") ? "parent" : nil, path: path, noteCount: nil)
    }

    func testReservedSourcesDestinationsAndParentsAreRejected() throws {
        for path in ["Private", "Work/Private/Child", "Work/Secret/Child", "Recently Deleted/Child"] {
            XCTAssertTrue(NotesOrganize.isOffLimits(path: path, blocked: ["Private", "Work/Secret"]))
            XCTAssertThrowsError(try NotesOrganize.validateFolderChange(folder(path), in: [],
                blocked: ["Private", "Work/Secret"]))
            XCTAssertThrowsError(try NotesOrganize.moveNotes(ids: ["n"], to: folder(path),
                blocked: ["Private", "Work/Secret"], snapshot: nil) { _ in
                XCTFail("Off-limits destinations must not write")
                return NSAppleEventDescriptor(string: "")
            })
        }
        for name in ["Notes", "Recently Deleted"] {
            XCTAssertThrowsError(try NotesOrganize.validateFolderChange(folder(name), in: [], blocked: []))
        }
        let parent = folder("Work")
        XCTAssertThrowsError(try NotesOrganize.validateFolderChange(parent, in: [], blocked: ["Work/Secret"]))
        XCTAssertThrowsError(try NotesOrganize.validateFolderChange(parent, in: [folder("Work/Private")], blocked: ["Private"]))
        XCTAssertNoThrow(try NotesOrganize.validateFolderChange(parent, in: [], blocked: ["Private"]))
        XCTAssertNoThrow(try NotesOrganize.validateFolderChange(folder("Work/Notes"), in: [], blocked: []))
        XCTAssertThrowsError(try NotesOrganize.ensure(path: "Work/Private/Child", account: nil, blocked: ["Private"], knownFolders: []))
    }

    func testMissingSnapshotWithPolicyRefusesBeforeAppleEvents() {
        for policy in [["Private"], ["Work/Secret"]] {
            XCTAssertThrowsError(try NotesOrganize.moveNotes(ids: ["n"], to: folder("Ideas"),
                blocked: policy, snapshot: nil) { _ in
                XCTFail("Missing snapshot with active policy must fail closed")
                return NSAppleEventDescriptor(string: "")
            })
        }
    }

    func testBothMoveScriptsCompileAndGateBeforeMutationOrTitleRead() throws {
        let script = NotesOrganize.moveScript(ids: ["n"], destinationID: "dest", blocked: ["Work/Private"])
        try compile(script)
        XCTAssertTrue(script.contains(NotesOrganize.liveFolderGuard))
        let check = try XCTUnwrap(script.range(of: "if my folderIsOffLimits(container of n, blocked)"))
        XCTAssertLessThan(check.lowerBound, try XCTUnwrap(script.range(of: "move n to dest")).lowerBound)
        let result = try NotesOrganize.moveNotes(ids: ["n"], to: folder("Ideas"), blocked: [], snapshot: nil) { source in
            try self.compile(source)
            XCTAssertTrue(source.contains(NotesOrganize.liveFolderGuard))
            let gate = try XCTUnwrap(source.range(of: "if my folderIsOffLimits(src, blocked)"))
            XCTAssertLessThan(gate.lowerBound, try XCTUnwrap(source.range(of: "set t to name of n")).lowerBound)
            XCTAssertLessThan(gate.lowerBound, try XCTUnwrap(source.range(of: "move n to dest")).lowerBound)
            return NSAppleEventDescriptor(string: "n" + NotesStore.separator + "blocked" + NotesStore.separator
                + "" + NotesStore.separator + "" + NotesStore.recordSeparator)
        }
        XCTAssertTrue(result.moved.isEmpty)
        XCTAssertEqual(result.failed.count, 1)
        XCTAssertNil(result.failed[0]["title"])
    }

    // Execute the production ancestry handler on synthetic records: no Notes data or TCC grant.
    func testLiveAncestryGuardRejectsBlockedAncestorsPathsAndUnresolvedParents() throws {
        func record(_ name: String, parent: String = "{class:account}") -> String {
            "{class:folder, name:" + NotesStore.quote(name) + ", id:" + NotesStore.quote(name) + ", container:" + parent + "}"
        }
        let work = record("Work")
        let privateChild = record("Child", parent: record("Private", parent: work))
        let cases: [(String, [String], Bool)] = [
            (privateChild, ["Private"], true),
            (privateChild, ["Work/Private"], true),
            (privateChild, ["Other/Private"], false),
            (record("Child", parent: record("Recently Deleted")), [], true),
            (record("Privateish", parent: work), ["Private"], false),
            (record("Child", parent: "missing value"), [], true),
            ("{class:folder, name:\"Unknown\", id:\"unknown\"}", [], true),
            (record("A/B"), ["Work/Private"], true),
            (record("private"), ["Private"], false)
        ]
        for (target, blocked, expected) in cases {
            let source = NotesOrganize.liveFolderGuard + "\n" + """
            tell application "Notes"
                set testFolder to \(target)
            end tell
            return folderIsOffLimits(testFolder, {\(blocked.map(NotesStore.quote).joined(separator: ", "))})
            """
            let script = try XCTUnwrap(NSAppleScript(source: headlessSource(source)))
            var error: NSDictionary?
            let result = script.executeAndReturnError(&error)
            XCTAssertNil(error, String(describing: error))
            XCTAssertEqual(result.booleanValue, expected, "target=\(target), policy=\(blocked)")
        }
    }

    // A headless runner cannot resolve app names through LaunchServices; the
    // explicit bundle path loads the same Notes dictionary without launching it.
    private func headlessSource(_ source: String) -> String {
        source.replacingOccurrences(of: "application \"Notes\"", with: "application \"/System/Applications/Notes.app\"")
    }

    private func compile(_ source: String) throws {
        let script = try XCTUnwrap(NSAppleScript(source: headlessSource(source)))
        var error: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&error), String(describing: error))
    }
}
