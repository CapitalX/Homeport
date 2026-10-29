import XCTest
@testable import Homeport

/// Running a shortcut and destroying a whole container must never ride along
/// with plain `write`: a client that reads other people's text can be steered
/// into calling either, and neither can be undone.
final class AuthScopeTests: XCTestCase {

    private let caller = TailnetIdentity.Caller(address: "100.100.100.100", userLogin: "owner@example")

    private func policy(_ scopes: [String], shortcuts: [String] = []) -> Auth.Policy {
        Auth.parsePolicy([
            "allowedUsers": ["owner@example"],
            "nodes": ["laptop": ["address": "100.100.100.100", "scopes": scopes]],
            "allowedShortcuts": shortcuts,
        ])
    }

    private func call(_ tool: String, _ arguments: JSONObject = [:]) -> JSONObject {
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
         "params": ["name": tool, "arguments": arguments] as JSONObject]
    }

    private func allowed(_ msg: JSONObject, _ scopes: [String]) -> Bool {
        (try? Auth.authorize(msg, as: caller, policy: policy(scopes))) != nil
    }

    // MARK: - Enrollment default

    func testNewDevicesAreReadOnlyByDefault() {
        XCTAssertEqual(Auth.defaultScopes, [.read])
    }

    // MARK: - shortcuts_run

    func testWriteNoLongerRunsShortcuts() {
        XCTAssertFalse(allowed(call("shortcuts_run", ["name": "Lights", "confirm": true]), ["read", "write"]))
        XCTAssertTrue(allowed(call("shortcuts_run", ["name": "Lights", "confirm": true]), ["read", "run"]))
    }

    func testBuildingStaysWrite() {
        XCTAssertTrue(allowed(call("shortcuts_build"), ["write"]))
    }

    func testShortcutAllowlistFailsClosed() {
        XCTAssertThrowsError(try ShortcutsTools.checkAllowed("Lights", against: []))
    }

    func testOnlyListedShortcutsRun() throws {
        let allowed = policy([], shortcuts: [" Lights ", ""]).allowedShortcuts
        XCTAssertEqual(allowed, ["Lights"], "trimmed, empty entries dropped")
        XCTAssertNoThrow(try ShortcutsTools.checkAllowed("Lights", against: allowed))
        XCTAssertNoThrow(try ShortcutsTools.checkAllowed("  Lights\n", against: allowed))
        XCTAssertThrowsError(try ShortcutsTools.checkAllowed("Unlock Door", against: allowed))
        XCTAssertThrowsError(try ShortcutsTools.checkAllowed("lights", against: allowed),
                             "case matters: Shortcuts keeps 'lights' and 'Lights' apart")
    }

    /// The allowlist is checked before `confirm`: setting the flag a model
    /// controls gets an unlisted shortcut nowhere.
    func testRunHandlerRefusesUnlistedNameBeforeAnythingElse() throws {
        let saved = ShortcutsTools.allowedShortcuts
        ShortcutsTools.allowedShortcuts = { ["Lights"] }
        defer { ShortcutsTools.allowedShortcuts = saved }
        let tool = try XCTUnwrap(ShortcutsTools.all.first { $0.name == "shortcuts_run" })
        XCTAssertThrowsError(try tool.handler(["name": "Unlock Door", "confirm": true])) { error in
            XCTAssertTrue("\(error)".contains("allowedShortcuts"), "\(error)")
        }
    }

    // MARK: - destroy

    func testContactDeleteAndMergeNeedDestroy() {
        for tool in ["contacts_delete", "contacts_merge", "reminders_bulk_delete"] {
            XCTAssertFalse(allowed(call(tool), ["read", "write"]), tool)
            XCTAssertTrue(allowed(call(tool), ["destroy"]), tool)
        }
    }

    func testSingleItemDeletesStayWrite() {
        for tool in ["reminders_delete", "calendar_delete_event"] {
            XCTAssertTrue(allowed(call(tool), ["write"]), tool)
        }
    }

    /// These two used to be `.read` for every action, so a read-only node
    /// could delete a whole calendar.
    func testContainerToolsAreScopedByAction() {
        XCTAssertTrue(allowed(call("calendar_calendars"), ["read"]))
        XCTAssertTrue(allowed(call("calendar_calendars", ["action": "list"]), ["read"]))
        XCTAssertFalse(allowed(call("calendar_calendars", ["action": "create"]), ["read"]))
        XCTAssertTrue(allowed(call("calendar_calendars", ["action": "create"]), ["write"]))
        XCTAssertFalse(allowed(call("calendar_calendars", ["action": "delete", "confirmDelete": true]),
                               ["read", "write"]))
        XCTAssertTrue(allowed(call("calendar_calendars", ["action": "delete"]), ["destroy"]))

        XCTAssertTrue(allowed(call("reminders_lists"), ["read"]))
        XCTAssertFalse(allowed(call("reminders_lists", ["action": "rename"]), ["read"]))
        XCTAssertTrue(allowed(call("reminders_lists", ["action": "rename"]), ["write"]))
        for action in ["merge", "delete"] {
            XCTAssertFalse(allowed(call("reminders_lists", ["action": action]), ["read", "write"]), action)
            XCTAssertTrue(allowed(call("reminders_lists", ["action": action]), ["destroy"]), action)
        }
    }

    func testUnknownActionFailsClosed() {
        XCTAssertEqual(Auth.requiredScope(forTool: "calendar_calendars", arguments: ["action": "purge"]),
                       .destroy)
        XCTAssertEqual(Auth.requiredScope(forTool: "reminders_lists", arguments: ["action": "Delete"]),
                       .destroy)
    }

    /// Every action a handler accepts has an explicit entry, so none falls
    /// through to the fail-closed default by accident.
    func testActionTablesCoverEveryAdvertisedAction() throws {
        let tools = CalendarTools.all + ReminderTools.all + NotesTools.all
        for (name, actions) in Auth.actionScopes {
            let tool = try XCTUnwrap(tools.first { $0.name == name }, name)
            let action = tool.inputSchema.object("properties")?.object("action")
            let advertised = Set(action?["enum"] as? [String] ?? [])
            XCTAssertFalse(advertised.isEmpty, name)
            XCTAssertEqual(advertised, Set(actions.keys), name)
        }
    }

    func testUnenrolledStillGetsNothing() {
        let other = TailnetIdentity.Caller(address: "100.100.100.101", userLogin: "owner@example")
        XCTAssertThrowsError(try Auth.authorize(call("calendar_calendars"), as: other,
                                                policy: policy(["read"])))
    }
}
