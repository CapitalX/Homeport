import XCTest
@testable import Homeport

/// The Messages read switch and the file roots: both are policy a model
/// cannot change, so the decisions are pure functions over policy and rows.
final class ReadModeAndPolicyTests: XCTestCase {

    private func message(handle: String?, text: String = "hello", reaction: String? = nil,
                         participants: [String] = [], attachments: Bool = false) -> ChatMessage {
        ChatMessage(rowId: 1, guid: "g1", text: text, date: Date(), isFromMe: false, handle: handle,
                    chatName: "chat", service: "iMessage", participants: participants,
                    hasAttachments: attachments, reaction: reaction, reactionTo: nil)
    }

    private let heartbeat = Auth.MessagesRead(mode: .heartbeat, fullReadHandles: [Auth.normalizeHandle("+1 (555) 000-0001")])

    // MARK: - Policy parsing

    func testMessagesReadDefaultsToHeartbeatAndFailsClosedOnATypo() {
        XCTAssertEqual(Auth.parseMessagesRead(nil), .heartbeat)
        XCTAssertEqual(Auth.parseMessagesRead([:]).mode, .heartbeat)
        XCTAssertEqual(Auth.parseMessagesRead(["mode": "full"]).mode, .full)
        XCTAssertEqual(Auth.parseMessagesRead(["mode": "heartbeat"]).mode, .heartbeat)
        // Reserved for a future local model: parsed, reported, not acted on.
        XCTAssertTrue(Auth.parseMessagesRead(["mode": "heartbeat", "local": true]).local)
        XCTAssertFalse(Auth.parseMessagesRead(["mode": "heartbeat"]).local)
        XCTAssertEqual(Auth.parseMessagesRead(["mode": "Off"]).mode, .off)
        XCTAssertEqual(Auth.parseMessagesRead(["mode": "hartbeat"]).mode, .off, "an unknown mode must not widen reads")
        let parsed = Auth.parseMessagesRead(["mode": "heartbeat", "fullReadHandles": ["+1 555-000-0001", "Someone@example.com"]])
        XCTAssertEqual(parsed.fullReadHandles, ["+15550000001", "someone@example.com"])
    }

    func testPolicyCarriesTheNewKeys() {
        let policy = Auth.parsePolicy([
            "allowedUsers": [], "nodes": [:],
            "messagesRead": ["mode": "heartbeat", "fullReadHandles": ["+15550000001"]],
            "filesRoots": ["~/Documents", ""]
        ])
        XCTAssertEqual(policy.messagesRead.mode, .heartbeat)
        XCTAssertEqual(policy.filesRoots, ["~/Documents"])
        let legacy = Auth.parsePolicy(["allowedUsers": [], "nodes": [:]])
        XCTAssertEqual(legacy.messagesRead, .heartbeat, "a fresh policy reads Messages as a heartbeat")
        XCTAssertTrue(legacy.filesRoots.isEmpty)
        XCTAssertEqual(legacy.hiddenNotes, .none)
    }

    func testHiddenNoteFoldersAcceptAListOrAnObjectAndFoldInTheOldKey() {
        XCTAssertEqual(Auth.parseHiddenNotes(["hiddenNoteFolders": ["Journal", "", "Work/Pay"]]).folders, ["Journal", "Work/Pay"])
        let object = Auth.parseHiddenNotes(["hiddenNoteFolders": ["folders": ["Journal"], "local": true] as JSONObject])
        XCTAssertEqual(object.folders, ["Journal"])
        XCTAssertTrue(object.local, "reserved for a future local model; nothing acts on it yet")
        // The former write-only list is now hidden: strictly more private, never less.
        let folded = Auth.parseHiddenNotes(["readBlockedNoteFolders": ["Private"], "hiddenNoteFolders": ["Journal", "Private"]])
        XCTAssertEqual(folded.folders, ["Journal", "Private"])
        XCTAssertFalse(folded.local)
        XCTAssertEqual(Auth.parseHiddenNotes([:]), .none)
    }

    func testHiddenReadLooksLikeNotFound() {
        let out = NoteGuard.filter(tool: "notes_read", args: ["id": "n1"],
                                   value: ["id": "n1", "folder": "Journal", "folderPath": "Journal", "body": "secret"],
                                   hiddenFolders: ["Journal"], isHiddenId: { _ in false }) as! JSONObject
        XCTAssertEqual(out.bool("notFound"), true)
        XCTAssertNil(out["body"])
        XCTAssertEqual(NoteGuard.scrubError(tool: "notes_read", args: ["id": "n1"], message: "Can't get note in Journal",
                                            hiddenFolders: ["Journal"], isHiddenId: { _ in false }), NoteGuard.notFoundError)
    }

    // MARK: - Heartbeat rows

    func testHeartbeatWithholdsTextButKeepsWhoAndWhen() {
        let row = MessageTools.row(message(handle: "+15550000002", attachments: true), idByGUID: [:],
                                   policy: heartbeat, contact: "Alex Example", attachments: nil)
        XCTAssertTrue(row["text"] is NSNull)
        XCTAssertEqual(row.bool("redacted"), true)
        XCTAssertEqual(row.string("handle"), "+15550000002")
        XCTAssertEqual(row.string("contact"), "Alex Example")
        XCTAssertEqual(row.bool("hasAttachments"), true)
        XCTAssertEqual(row.string("direction"), "received")
        XCTAssertNil(row["attachments"], "attachment names are content")
    }

    func testAnEnrolledHandleReadsInFullEvenInHeartbeat() {
        let row = MessageTools.row(message(handle: "+15550000001", text: "see you at 6"), idByGUID: [:],
                                   policy: heartbeat, contact: nil, attachments: nil)
        XCTAssertEqual(row.string("text"), "see you at 6")
        XCTAssertNil(row["redacted"])
    }

    func testReactionsAreOnlyFlaggedInHeartbeat() {
        let row = MessageTools.row(message(handle: "+15550000002", text: "Liked \"x\"", reaction: "liked"), idByGUID: [:],
                                   policy: heartbeat, contact: nil, attachments: nil)
        XCTAssertEqual(row.bool("isReaction"), true)
        XCTAssertNil(row["reaction"])
        let full = MessageTools.row(message(handle: "+15550000002", text: "Liked \"x\"", reaction: "liked"), idByGUID: [:],
                                    policy: .full, contact: nil, attachments: nil)
        XCTAssertEqual(full.string("reaction"), "liked")
        XCTAssertEqual(full.string("text"), "")
    }

    func testSearchIsRefusedInHeartbeatUnlessPinnedToAnEnrolledHandle() {
        XCTAssertThrowsError(try MessageTools.validateSearch("invoice", handle: nil, policy: heartbeat))
        XCTAssertThrowsError(try MessageTools.validateSearch("invoice", handle: "+15550000002", policy: heartbeat))
        XCTAssertNoThrow(try MessageTools.validateSearch("invoice", handle: "+15550000001", policy: heartbeat))
        XCTAssertNoThrow(try MessageTools.validateSearch("invoice", handle: nil, policy: .full))
        XCTAssertNoThrow(try MessageTools.validateSearch(nil, handle: nil, policy: heartbeat))
    }

    func testOffRefusesWithAHint() throws {
        let server = MCPServer(tools: [Tool(name: "t", description: "", inputSchema: Schema.object([:]),
                                            handler: { _ in throw ToolError("nope", hint: "do this") })])
        var out: JSONObject?
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "t", "arguments": [:]] as JSONObject]) { out = $0 }
        let text = ((try XCTUnwrap(out?.object("result")))["content"] as? [JSONObject])?.first?.string("text") ?? ""
        XCTAssertTrue(text.contains("Error: nope"), text)
        XCTAssertTrue(text.contains("Hint: do this"), text)
    }

    // MARK: - File roots

    func testPathsOutsideTheRootsAreRefusedAndSymlinksCannotEscape() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("roots-\(UUID().uuidString)")
        let root = base.appendingPathComponent("Documents")
        let outside = base.appendingPathComponent("Secrets")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("no".utf8).write(to: outside.appendingPathComponent("b.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: base) }

        let roots = FilesPolicy.roots(from: [root.path, base.appendingPathComponent("missing").path], home: base)
        XCTAssertEqual(roots.count, 1, "a root that does not exist is not a root")

        XCTAssertEqual(try FilesPolicy.resolve(root.appendingPathComponent("a.txt").path, roots: roots, home: base).lastPathComponent, "a.txt")
        XCTAssertEqual(try FilesPolicy.resolve("~/Documents/a.txt", roots: roots, home: base).lastPathComponent, "a.txt")
        XCTAssertThrowsError(try FilesPolicy.resolve(outside.appendingPathComponent("b.txt").path, roots: roots, home: base))
        XCTAssertThrowsError(try FilesPolicy.resolve(root.appendingPathComponent("../Secrets/b.txt").path, roots: roots, home: base))
        XCTAssertThrowsError(try FilesPolicy.resolve(root.appendingPathComponent("link/b.txt").path, roots: roots, home: base),
                             "a symlink inside a root must not reach outside it")
        // A destination that does not exist yet resolves through its parent.
        XCTAssertNoThrow(try FilesPolicy.resolve("~/Documents/new/file.m4a", roots: roots, home: base, mustExist: false))
        XCTAssertThrowsError(try FilesPolicy.resolve("~/Documents/link/new.m4a", roots: roots, home: base, mustExist: false))
        XCTAssertThrowsError(try FilesPolicy.resolve("~/Documents/a.txt", roots: [], home: base), "no roots means off")
    }

    func testSpotlightQueryQuotesUserText() {
        let q = FilesTools.searchQuery(text: "tax \"2025\" \\ notes", kind: "pdf", modifiedAfterDays: 2)
        XCTAssertTrue(q.contains("\\\"2025\\\""))
        XCTAssertTrue(q.contains("kMDItemContentTypeTree == \"com.adobe.pdf\""))
        XCTAssertTrue(q.contains("$time.now(-172800)"))
    }
}
