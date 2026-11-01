import AVFoundation
import Foundation
import Speech

/// Transcripts stay in memory; only a temporary audio copy is opened by Speech.
enum OnDeviceTranscript {
    struct Key: Hashable {
        let id: String
        let size: Int
        let modified: Date

        init(id: String, url: URL) throws {
            // URL resource values can be cached on the URL instance across audio edits.
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date else {
                throw ToolError("Could not read the recording's size and modification date.")
            }
            self.id = id
            self.size = size
            self.modified = modified
        }
    }

    struct Value {
        let transcript: Transcript
        let durationSeconds: Double
    }

    final class Cache {
        private let lock = NSLock()
        private var values: [Key: Value] = [:]

        func get(_ key: Key) -> Value? {
            lock.lock(); defer { lock.unlock() }
            return values[key]
        }

        func set(_ value: Value, for key: Key) {
            lock.lock(); defer { lock.unlock() }
            if values[key] == nil, values.count >= 64, let first = values.keys.first {
                values.removeValue(forKey: first)
            }
            values[key] = value
        }
    }

    private static let cache = Cache()

    @available(macOS 26, *)
    static func installedLocale() async -> Locale? {
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current)
        if locale == nil {
            locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
        }
        guard let locale else { return nil }
        let installed = await SpeechTranscriber.installedLocales
        return installed.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) } ? locale : nil
    }

    @available(macOS 26, *)
    static func transcribe(id: String, url: URL) throws -> (value: Value, cached: Bool) {
        try CallDeadline.check()
        guard try EmbeddedTranscript.extract(from: url) == nil else {
            throw ToolError("This recording already has an embedded transcript.",
                            hint: "Use voicememos_transcript to read it.")
        }
        let key = try Key(id: id, url: url)
        if let value = cache.get(key) { return (value, true) }

        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("homeport-transcribe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temp) }
        let copy = temp.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: copy)
        try CallDeadline.check()

        let done = DispatchSemaphore(value: 0)
        let box = MapsTools.ResultBox<Value>()
        Task {
            do { box.set(.success(try await analyze(copy))) }
            catch { box.set(.failure(error)) }
            done.signal()
        }
        // Keep the lane and audio copy until Speech finishes; the dispatcher promotes slow reads to jobs.
        done.wait()
        let value = try box.get()
        cache.set(value, for: key)
        return (value, false)
    }

    @available(macOS 26, *)
    private static func analyze(_ url: URL) async throws -> Value {
        guard let locale = await installedLocale() else {
            throw ToolError("The on-device speech model for this Mac's locale (or en-US fallback) is not installed.",
                            hint: "Install that language's speech model in macOS before retrying; Homeport does not download models.")
        }
        do {
            let file = try AVAudioFile(forReading: url)
            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            async let collected: String = {
                var text = ""
                for try await result in transcriber.results { text += String(result.text.characters) }
                return text
            }()
            do {
                if let last = try await analyzer.analyzeSequence(from: file) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                let text = try await collected
                return Value(transcript: Transcript(text: text, source: .onDevice, segments: []),
                             durationSeconds: (Double(file.length) / file.processingFormat.sampleRate * 10).rounded() / 10)
            } catch {
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } catch {
            // Framework errors must never put recognized speech into an error reply or log.
            throw ToolError("On-device transcription failed.", hint: "Check that the audio plays and retry.")
        }
    }
}
