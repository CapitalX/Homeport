import XCTest
@testable import Homeport

final class CoreToolsTests: XCTestCase {
    func testRegistryAndSecurityTablesContainExactlyTheCoreTools() {
        _ = MCPServer()
        let expected: Set<String> = [
            "calendar_calendars", "calendar_query", "calendar_create_event",
            "calendar_update_event", "calendar_delete_event",
            "reminders_lists", "reminders_query", "reminders_create", "reminders_update",
            "reminders_complete", "reminders_delete", "reminders_bulk_create",
            "reminders_bulk_update", "reminders_bulk_delete",
            "contacts_query", "contacts_create", "contacts_update", "contacts_delete",
            "contacts_duplicates", "contacts_merge", "contacts_groups",
            "notes_query", "notes_read", "notes_create", "notes_append", "notes_folders",
            "messages_query", "messages_send", "voicememos_list", "voicememos_transcript",
            "bridge_ping", "bridge_batch", "bridge_job"
        ]
        XCTAssertEqual(Set(MCPServer.registeredToolNames), expected)
        XCTAssertEqual(Set(Auth.toolScopes.keys), expected)
        XCTAssertEqual(Set(Untrusted.toolTrust.keys), expected)
        XCTAssertEqual(Set(Auth.Scope.allCases.map(\.rawValue)), ["read", "write", "message", "destroy"])
    }

    func testVoiceMemoSchemasOnlyOfferMetadataAndExistingTranscripts() throws {
        let list = try XCTUnwrap(VoiceMemoTools.all.first { $0.name == "voicememos_list" })
        let transcript = try XCTUnwrap(VoiceMemoTools.all.first { $0.name == "voicememos_transcript" })
        XCTAssertEqual(Set(list.inputSchema.object("properties")!.keys), ["limit", "since"])
        XCTAssertEqual(Set(transcript.inputSchema.object("properties")!.keys), ["id", "segments", "maxWords"])
    }

    func testHandshakeOnlyAdvertisesTools() {
        var response: JSONObject?
        MCPServer().handle(["jsonrpc": "2.0", "id": 1, "method": "initialize"]) { response = $0 }
        XCTAssertEqual(Set(response!.object("result")!.object("capabilities")!.keys), ["tools"])
    }
}
