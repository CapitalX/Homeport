import XCTest
@testable import Homeport

/// The one way policy.json is edited by code: the subcommand, the settings page
/// and its JSON calls all go through PolicyFile and Admin.apply.
final class PolicyFileTests: XCTestCase {

    private var url: URL!

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("policy.json")
        Keychain.backend = MemoryKeychain()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func reread() throws -> JSONObject {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? JSONObject)
    }

    func testAMissingFileStartsEmptyAndWritesOwnerOnly() throws {
        var file = try PolicyFile(url: url)
        XCTAssertEqual(file.policy.messagesRead.mode, .heartbeat)
        file.hideFolder("Journal")
        try file.write()
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
        let root = try reread()
        XCTAssertEqual((root["hiddenNoteFolders"] as? JSONObject)?["folders"] as? [String], ["Journal"])
        XCTAssertEqual(root["allowedUsers"] as? [String], [])
    }

    func testUnknownKeysSurviveAndTheOldReadBlockKeyIsFoldedAway() throws {
        try Data("""
        {"allowedUsers":["a@b"],"nodes":{"x":{"address":"100.100.100.1","scopes":["read"]}},
         "readBlockedNoteFolders":["Private"],"somethingElse":{"keep":true}}
        """.utf8).write(to: url)
        var file = try PolicyFile(url: url)
        XCTAssertEqual(file.hiddenFolders, ["Private"])
        file.hideFolder("Journal")
        try file.write()
        let root = try reread()
        XCTAssertNil(root["readBlockedNoteFolders"])
        XCTAssertEqual((root["hiddenNoteFolders"] as? JSONObject)?["folders"] as? [String], ["Private", "Journal"])
        XCTAssertEqual((root["somethingElse"] as? JSONObject)?["keep"] as? Bool, true)
        XCTAssertEqual(root["allowedUsers"] as? [String], ["a@b"])
        try file.unhideFolder("Private")
        XCTAssertEqual(file.hiddenFolders, ["Journal"])
        XCTAssertThrowsError(try file.unhideFolder("Nope"))
    }

    func testMessagesEditsNormalizeHandlesAndKeepLocal() throws {
        var file = try PolicyFile(url: url)
        try file.allowHandle("+1 (555) 000-0101")
        try file.allowHandle("Someone@Example.com")
        XCTAssertThrowsError(try file.allowHandle("not a handle"))
        XCTAssertEqual(file.messagesRead.fullReadHandles, ["+15550000101", "someone@example.com"])
        file.setMessages(mode: .full)
        file.setMessages(local: true)
        XCTAssertEqual(file.messagesRead.mode, .full)
        XCTAssertTrue(file.messagesRead.local)
        XCTAssertEqual(file.messagesRead.fullReadHandles.count, 2, "setting the mode keeps the handles")
        try file.revokeHandle("555 000 0101")
        XCTAssertEqual(file.messagesRead.fullReadHandles, ["someone@example.com"])
        XCTAssertThrowsError(try file.revokeHandle("+15550009999"))
        try file.write()
        XCTAssertEqual(try PolicyFile(url: url).messagesRead.mode, .full)
    }

    func testLocalModelAndFilesRoots() throws {
        var file = try PolicyFile(url: url)
        file.setLocalModel(Auth.LocalModel(endpoint: "http://127.0.0.1:11434/v1", headerName: "X-Org", headerValue: "team"))
        file.setFilesRoots(["~/Documents", "", "~/Documents"])
        try file.write()
        let again = try PolicyFile(url: url)
        XCTAssertEqual(again.localModel.endpoint, "http://127.0.0.1:11434/v1")
        XCTAssertEqual(again.localModel.headerName, "X-Org")
        XCTAssertEqual(again.filesRoots, ["~/Documents"])
        var cleared = again
        cleared.setLocalModel(.none)
        try cleared.write()
        XCTAssertNil(try reread()["localModel"])
    }

    // MARK: - The settings page's save

    func testAdminApplyValidatesAndRecordsShapeOnly() throws {
        var file = try PolicyFile(url: url)
        let detail = try Admin.apply([
            "hiddenNoteFolders": ["Journal", "Work/Pay"], "hiddenLocal": true,
            "messagesMode": "heartbeat", "fullReadHandles": ["+1 555 000 0101"], "messagesLocal": false,
            "localModel": ["endpoint": "http://127.0.0.1:11434/v1", "headerName": "", "headerValue": "ignored"] as JSONObject
        ], to: &file)
        XCTAssertEqual(detail["hiddenFolders"] as? Int, 2)
        XCTAssertEqual(detail["fullReadHandles"] as? Int, 1)
        XCTAssertEqual(detail["messagesMode"] as? String, "heartbeat")
        XCTAssertNil(detail["handles"], "handles themselves never reach the audit log")
        let p = file.policy
        XCTAssertEqual(p.hiddenNotes.folders, ["Journal", "Work/Pay"])
        XCTAssertTrue(p.hiddenNotes.local)
        XCTAssertEqual(p.messagesRead.fullReadHandles, ["+15550000101"])
        XCTAssertEqual(p.localModel.headerValue, "", "a value without a header name is dropped")

        XCTAssertThrowsError(try Admin.apply(["messagesMode": "loud"], to: &file))
        XCTAssertThrowsError(try Admin.apply(["fullReadHandles": ["bob"]], to: &file))
        XCTAssertThrowsError(try Admin.apply(["localModel": ["endpoint": "ftp://x"] as JSONObject], to: &file))
        XCTAssertEqual(file.policy.messagesRead.mode, .heartbeat, "a refused save changes nothing")
    }

    func testAdminSummaryMatchesWhatTheFileHolds() throws {
        var file = try PolicyFile(url: url)
        file.hideFolder("Journal")
        file.setMessages(mode: .off)
        let s = Admin.summary(file.policy)
        XCTAssertEqual(s["hiddenNoteFolders"] as? [String], ["Journal"])
        XCTAssertEqual(s.string("messagesMode"), "off")
        XCTAssertEqual((s["localModel"] as? JSONObject)?.string("endpoint"), "")
    }

    // MARK: - The subcommand

    func testPolicyCommandEditsAndDescribes() {
        var out: [String] = []
        let say: (String) -> Void = { out.append($0) }
        XCTAssertEqual(PolicyCommand.run(["hide-folder", "Journal"], policyURL: url, out: say), 0)
        XCTAssertEqual(PolicyCommand.run(["messages", "mode", "full"], policyURL: url, out: say), 0)
        XCTAssertEqual(PolicyCommand.run(["messages", "allow", "+1 555 000 0101"], policyURL: url, out: say), 0)
        XCTAssertEqual(PolicyCommand.run(["local", "endpoint", "http://127.0.0.1:11434/v1"], policyURL: url, out: say), 0)
        XCTAssertEqual(PolicyCommand.run(["local", "notes", "on"], policyURL: url, out: say), 0)
        XCTAssertEqual(PolicyCommand.run(["local", "token"], policyURL: url, out: say, readSecret: { "sk-test" }), 0)
        XCTAssertTrue(Keychain.hasToken())
        XCTAssertEqual(PolicyCommand.run(["messages", "mode", "loud"], policyURL: url, out: say), 1)
        XCTAssertEqual(PolicyCommand.run(["bogus"], policyURL: url, out: say), 1)
        let shown = out.last ?? ""
        XCTAssertTrue(shown.contains("hidden notes folders: Journal"), shown)
        XCTAssertTrue(shown.contains("messages: full; full read for +15550000101"), shown)
        XCTAssertTrue(shown.contains("local model: http://127.0.0.1:11434/v1; token in keychain"), shown)
        XCTAssertTrue(shown.contains("[local: on, reserved]"), shown)
        XCTAssertEqual(PolicyCommand.run(["local", "token"], policyURL: url, out: say, readSecret: { "" }), 0)
        XCTAssertFalse(Keychain.hasToken())
    }

    // MARK: - Reaching the page

    private func head(_ method: String, _ path: String, _ headers: [String: String] = [:]) -> HTTPRequest.Head {
        var h = ["x-forwarded-for": "100.100.100.1", "host": "mac.example.ts.net"]
        for (k, v) in headers { h[k.lowercased()] = v }
        return HTTPRequest.Head(method: method, path: path, headers: h, contentLength: 0)
    }

    func testAdminRoutesNeedIdentityAndASameOriginJSONPost() throws {
        // Short: sun_path holds 103 bytes.
        let sock = (NSTemporaryDirectory() as NSString).appendingPathComponent("pf-\(UUID().uuidString.prefix(8))/s")
        defer { try? FileManager.default.removeItem(atPath: (sock as NSString).deletingLastPathComponent) }
        let transport = try HTTPTransport(socketPath: sock, allowedUIDs: [getuid()], server: MCPServer())
        guard case .admin = transport.screen(head("GET", "/admin")) else { return XCTFail("GET /admin with identity is the page") }
        guard case .reply(401, _) = transport.screen(HTTPRequest.Head(method: "GET", path: "/admin", headers: [:], contentLength: 0)) else {
            return XCTFail("no identity, no page")
        }
        guard case .reply(403, _) = transport.screen(head("POST", "/admin/api/policy", ["content-type": "application/json"])) else {
            return XCTFail("a POST without Origin is not from the page")
        }
        guard case .reply(403, _) = transport.screen(head("POST", "/admin/api/policy",
                ["content-type": "application/json", "origin": "https://other.example.ts.net"])) else {
            return XCTFail("another host's page may not save")
        }
        guard case .reply(415, _) = transport.screen(head("POST", "/admin/api/policy", ["origin": "https://mac.example.ts.net"])) else {
            return XCTFail("form bodies are refused")
        }
        guard case .admin = transport.screen(head("POST", "/admin/api/policy",
                ["content-type": "application/json", "origin": "https://mac.example.ts.net"])) else {
            return XCTFail("same-origin JSON POST reaches Admin")
        }
        guard case .reply(405, _) = transport.screen(head("DELETE", "/admin")) else { return XCTFail("only GET and POST") }
    }

    func testAdminScopeIsRequiredAndNoToolCanHaveIt() {
        let caller = TailnetIdentity.Caller(address: "100.100.100.1", userLogin: "owner@example")
        func policy(_ scopes: [String]) -> Auth.Policy {
            Auth.parsePolicy(["allowedUsers": ["owner@example"],
                              "nodes": ["laptop": ["address": "100.100.100.1", "scopes": scopes]]])
        }
        XCTAssertThrowsError(try Auth.authorizeAdmin(caller, policy: policy(["read", "write", "destroy", "message"])))
        XCTAssertNoThrow(try Auth.authorizeAdmin(caller, policy: policy(["admin"])))
        XCTAssertThrowsError(try Auth.authorizeAdmin(TailnetIdentity.Caller(address: "100.100.100.2", userLogin: "owner@example"),
                                                     policy: policy(["admin"])))
        XCTAssertFalse(Auth.toolScopes.values.contains(.admin))
        XCTAssertFalse(Auth.actionScopes.values.contains { $0.values.contains(.admin) })
    }

    func testThePageServesItselfAndNoRemoteScript() {
        XCTAssertTrue(AdminPage.html.contains("<title>Homeport Settings</title>"))
        XCTAssertFalse(AdminPage.html.contains("<script src="), "the page carries its own script; the CSP allows nothing else")
        XCTAssertTrue(AdminPage.html.contains("/admin/api/state"))
        XCTAssertTrue(AdminPage.html.contains("/admin/api/policy"))
    }
}
