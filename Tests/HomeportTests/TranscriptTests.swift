import XCTest
@testable import Homeport

final class TranscriptTests: XCTestCase {
    private func word(_ value: UInt32) -> Data {
        var big = value.bigEndian
        return withUnsafeBytes(of: &big) { Data($0) }
    }

    private func atom(_ type: Data, _ body: Data) -> Data {
        word(UInt32(body.count + 8)) + type + body
    }

    private func file(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".qta")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testExistingEmbeddedTranscriptKeepsTextAndTimings() throws {
        let payload = Data(#"{"runs":["Hello ",0,"world",1],"attributeTable":[{"timeRange":[0,0.5]},{"timeRange":[0.5,1]}]}"#.utf8)
        let key = atom(Data("mdta".utf8), Data("com.apple.VoiceMemos.tsrp".utf8))
        let keys = atom(Data("keys".utf8), word(0) + word(1) + key)
        let value = atom(Data("data".utf8), word(1) + word(0) + payload)
        let list = atom(Data("ilst".utf8), atom(word(1), value))
        let data = atom(Data("moov".utf8), atom(Data("trak".utf8), atom(Data("meta".utf8), keys + list)))
        let url = try file(data)
        let transcript = try XCTUnwrap(EmbeddedTranscript.extract(from: url))
        XCTAssertEqual(transcript.text, "Hello world")
        XCTAssertEqual(transcript.source, .embedded)
        XCTAssertEqual(transcript.wordCount, 2)
        XCTAssertEqual(transcript.segments.map(\.start), [0, 0.5])
        XCTAssertEqual(transcript.segments.map(\.end), [0.5, 1])
        if #available(macOS 26, *) {
            XCTAssertThrowsError(try OnDeviceTranscript.transcribe(id: "embedded", url: url)) { error in
                XCTAssertTrue((error as? ToolError)?.hint?.contains("voicememos_transcript") == true)
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), data, "reading must never modify a recording")
    }

    func testRecordingWithoutEmbeddedTranscriptReturnsNilWithoutChangingIt() throws {
        let data = atom(Data("mdat".utf8), Data([0, 1, 2, 3]))
        let url = try file(data)
        XCTAssertNil(try EmbeddedTranscript.extract(from: url))
        XCTAssertEqual(try Data(contentsOf: url), data)
    }
}
