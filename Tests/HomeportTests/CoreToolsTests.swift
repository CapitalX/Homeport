import XCTest
@testable import Homeport

final class CoreToolsTests: XCTestCase {
    func testRegistryAndSecurityTablesContainExactlyTheCoreTools() {
        _ = MCPServer()
        let expected: Set<String> = [
            "calendar_calendars", "calendar_query", "calendar_freebusy", "calendar_create_event",
            "calendar_update_event", "calendar_delete_event",
            "reminders_lists", "reminders_query", "reminders_create", "reminders_update",
            "reminders_complete", "reminders_delete", "reminders_bulk_create",
            "reminders_bulk_update", "reminders_bulk_delete",
            "contacts_query", "contacts_create", "contacts_update", "contacts_delete",
            "contacts_duplicates", "contacts_merge", "contacts_groups", "contacts_me", "contacts_vcard",
            "notes_query", "notes_read", "notes_create", "notes_append", "notes_folders",
            "notes_update", "notes_attachments",
            "messages_query", "messages_chats", "messages_send",
            "voicememos_list", "voicememos_transcript", "voicememos_transcribe", "voicememos_export",
            "maps_search", "maps_geocode", "maps_directions",
            "files_list", "files_search", "files_recent", "files_read",
            "bridge_ping", "bridge_batch", "bridge_job"
        ]
        XCTAssertEqual(Set(MCPServer.registeredToolNames), expected)
        XCTAssertEqual(Set(Auth.toolScopes.keys), expected)
        XCTAssertEqual(Set(Untrusted.toolTrust.keys), expected)
        XCTAssertEqual(Set(Auth.Scope.allCases.map(\.rawValue)), ["read", "write", "message", "destroy", "admin"])
        XCTAssertFalse(Auth.toolScopes.values.contains(.admin), "no tool may require admin: the settings page is not a tool")
    }

    func testVoiceMemoSchemas() throws {
        let list = try XCTUnwrap(VoiceMemoTools.all.first { $0.name == "voicememos_list" })
        let transcript = try XCTUnwrap(VoiceMemoTools.all.first { $0.name == "voicememos_transcript" })
        XCTAssertEqual(Set(list.inputSchema.object("properties")!.keys), ["limit", "since"])
        let export = try XCTUnwrap(VoiceMemoTools.all.first { $0.name == "voicememos_export" })
        XCTAssertEqual(Set(export.inputSchema.object("properties")!.keys), ["id", "destination", "filename", "overwrite"])
        XCTAssertEqual(Set(transcript.inputSchema.object("properties")!.keys), ["id", "segments", "maxWords"])
        let transcribe = try XCTUnwrap(VoiceMemoTools.all.first { $0.name == "voicememos_transcribe" })
        XCTAssertEqual(Set(transcribe.inputSchema.object("properties")!.keys), ["id", "maxWords"])
        XCTAssertEqual(transcribe.inputSchema["required"] as? [String], ["id"])
    }

    func testHandshakeOnlyAdvertisesTools() {
        var response: JSONObject?
        MCPServer().handle(["jsonrpc": "2.0", "id": 1, "method": "initialize"]) { response = $0 }
        XCTAssertEqual(Set(response!.object("result")!.object("capabilities")!.keys), ["tools"])
    }
}
