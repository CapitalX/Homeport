import XCTest
@testable import Homeport

final class OnDeviceTranscriptTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testSyntheticAudioTranscriptionAndCacheHit() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires macOS 26+.") }
        guard await OnDeviceTranscript.installedLocale() != nil else {
            throw XCTSkip("The selected locale's on-device speech model is not installed.")
        }
        let url = try temporaryDirectory().appendingPathComponent("synthetic.aiff")
        let sentence = "The garden has green trees and bright flowers. We walk along the river every morning and watch the birds fly over the water."
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, sentence]
        say.standardOutput = FileHandle.nullDevice
        say.standardError = FileHandle.nullDevice
        try say.run()
        say.waitUntilExit()
        XCTAssertEqual(say.terminationStatus, 0)
        let original = try Data(contentsOf: url)

        let id = UUID().uuidString
        let result = try OnDeviceTranscript.transcribe(id: id, url: url)
        let expected = sentence.split(separator: " ").count
        XCTAssertLessThanOrEqual(abs(result.value.transcript.wordCount - expected), Int(Double(expected) * 0.2))
        // Assert booleans so XCTest never prints recognized speech on failure.
        XCTAssertTrue(result.value.transcript.text.lowercased().contains("garden"))
        XCTAssertEqual(result.value.transcript.source, .onDevice)
        XCTAssertGreaterThan(result.value.durationSeconds, 0)
        XCTAssertFalse(result.cached)
        let cached = try OnDeviceTranscript.transcribe(id: id, url: url)
        XCTAssertTrue(cached.cached)
        XCTAssertEqual(cached.value.transcript.wordCount, result.value.transcript.wordCount)
        XCTAssertTrue(try Data(contentsOf: url) == original, "Transcription must not modify the source audio.")
    }

    func testCacheMissesWhenSizeOrModificationDateChanges() throws {
        let url = try temporaryDirectory().appendingPathComponent("synthetic.aiff")
        try Data([0]).write(to: url)
        let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: url.path)
        let key = try OnDeviceTranscript.Key(id: "synthetic", url: url)
        let cache = OnDeviceTranscript.Cache()
        cache.set(.init(transcript: Transcript(text: "", source: .onDevice, segments: []), durationSeconds: 0), for: key)
        XCTAssertNotNil(cache.get(try .init(id: "synthetic", url: url)))
        XCTAssertNil(cache.get(try .init(id: "another", url: url)))

        try Data([0, 1]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: url.path)
        XCTAssertNil(cache.get(try .init(id: "synthetic", url: url)))

        try Data([0]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: initialDate.addingTimeInterval(1)], ofItemAtPath: url.path)
        XCTAssertNil(cache.get(try .init(id: "synthetic", url: url)))
    }
}
