import Foundation

enum VoiceMemoTools {
    static let all: [Tool] = [listTool, transcriptTool, transcribeTool, exportTool]

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static func summary(_ memo: VoiceMemo) -> JSONObject {
        var out: JSONObject = [
            "id": memo.uniqueId,
            "file": memo.filename,
            "date": dateFormatter.string(from: memo.date),
            "durationMinutes": (memo.duration / 60 * 10).rounded() / 10,
            "hasEmbeddedTranscript": memo.isQuickTimeAudio,
            "untitled": memo.hasDefaultLabel
        ]
        if !memo.hasDefaultLabel, let label = memo.customLabel { out["title"] = label }
        if let folder = memo.folder { out["folder"] = folder }
        return out
    }

    // MARK: voicememos_list

    private static let listTool = Tool(
        name: "voicememos_list",
        description: """
        List Voice Memos recordings with metadata, newest first.
        """,
        inputSchema: Schema.object([
            "limit": Schema.integer("Max recordings to return, newest first (default 25)"),
            "since": Schema.string("Only recordings on or after this date (yyyy-MM-dd)")
        ]),
        handler: { args in
            let memos = try VoiceMemoStore.all()
            let limit = args.int("limit") ?? 25

            var since: Date?
            if let raw = args.string("since") {
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd"
                f.locale = Locale(identifier: "en_US_POSIX")
                guard let parsed = f.date(from: raw) else {
                    throw ToolError("`since` must be yyyy-MM-dd; got \"\(raw)\".")
                }
                since = parsed
            }

            var rows: [JSONObject] = []
            for memo in memos {
                if let since, memo.date < since { continue }

                rows.append(summary(memo))
                if rows.count >= limit { break }
            }

            return ["count": rows.count, "recordings": rows]
        }
    )

    // MARK: voicememos_export

    private static let exportTool = Tool(
        name: "voicememos_export",
        description: """
        Copy one recording's audio file to a folder on the Mac, inside the configured file roots \
        (`filesRoots` in policy.json), so another tool or person can use it. The library itself is \
        never changed. Returns the written path and size. `filename` defaults to the recording's own.
        """,
        inputSchema: Schema.object([
            "id": Schema.string("Recording id or filename from voicememos_list"),
            "destination": Schema.string("Folder to write into (absolute or ~-relative; must be inside a file root)"),
            "filename": Schema.string("Name for the copy (default: the recording's file name)"),
            "overwrite": Schema.boolean("Replace an existing file of that name (default false)")
        ], required: ["id", "destination"]),
        handler: { args in
            let memo = try VoiceMemoStore.find(id: try requireString(args, "id", "recording id or filename"))
            let folder = try FilesPolicy.resolve(try requireString(args, "destination", "destination folder"))
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
                throw ToolError("`destination` must be an existing folder.")
            }
            let name = (args.string("filename")?.isEmpty == false ? args.string("filename")! : memo.filename)
            guard !name.contains("/"), !name.hasPrefix(".") else { throw ToolError("`filename` must be a plain file name.") }
            let target = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: target.path) {
                guard args.bool("overwrite") == true else {
                    throw ToolError("\(target.path) already exists.", hint: "Pass overwrite: true or another filename.")
                }
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.copyItem(at: memo.url, to: target)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int) ?? 0
            return ["exported": ["id": memo.uniqueId, "from": memo.filename, "path": target.path, "bytes": bytes]]
        }
    )

    // MARK: voicememos_transcript

    private static let transcriptTool = Tool(
        name: "voicememos_transcript",
        description: """
        Read the existing transcript embedded in a Voice Memos recording. No transcription is performed.
        Recordings without an embedded transcript return an error. Set `segments` to true for word-level timings.
        """,
        inputSchema: Schema.object([
            "id": Schema.string("Recording id or filename from voicememos_list"),
            "segments": Schema.boolean("Include word-level timings (default false)"),
            "maxWords": Schema.integer("Truncate to this many words (default: no limit)")
        ], required: ["id"]),
        handler: { args in
            let memo = try VoiceMemoStore.find(id: try requireString(args, "id", "recording id or filename"))
            guard let transcript = try EmbeddedTranscript.extract(from: memo.url) else {
                throw ToolError("No transcript available for \(memo.filename).")
            }

            var text = transcript.text
            var truncated = false
            if let maxWords = args.int("maxWords"), maxWords > 0 {
                let words = text.split(separator: " ")
                if words.count > maxWords {
                    text = words.prefix(maxWords).joined(separator: " ")
                    truncated = true
                }
            }

            var out: JSONObject = [
                "id": memo.uniqueId,
                "file": memo.filename,
                "date": dateFormatter.string(from: memo.date),
                "source": transcript.source.rawValue,
                "wordCount": transcript.wordCount,
                "truncated": truncated,
                "text": text
            ]
            if args.bool("segments") == true {
                out["segments"] = transcript.segments.map {
                    ["text": $0.text, "start": ($0.start * 100).rounded() / 100, "end": ($0.end * 100).rounded() / 100]
                }
            }
            return out
        }
    )

    // MARK: voicememos_transcribe

    private static let transcribeTool = Tool(
        name: "voicememos_transcribe",
        description: """
        Transcribe a Voice Memo on the Mac, offline, only when it has no embedded transcript.
        Requires macOS 26+ and an installed speech model. Takes roughly a few seconds per minute
        of audio; long memos come back as a bridge_job automatically. Results are cached in memory.
        """,
        inputSchema: Schema.object([
            "id": Schema.string("Recording id or filename from voicememos_list"),
            "maxWords": Schema.integer("Truncate to this many words (default: no limit)")
        ], required: ["id"]),
        handler: { args in
            guard #available(macOS 26, *) else {
                throw ToolError("On-device transcription requires macOS 26 or later.")
            }
            let memo = try VoiceMemoStore.find(id: try requireString(args, "id", "recording id or filename"))
            let result = try OnDeviceTranscript.transcribe(id: memo.uniqueId, url: memo.url)
            let transcript = result.value.transcript
            var text = transcript.text
            var truncated = false
            if let maxWords = args.int("maxWords"), maxWords > 0 {
                let words = text.split(separator: " ")
                if words.count > maxWords {
                    text = words.prefix(maxWords).joined(separator: " ")
                    truncated = true
                }
            }
            return ["id": memo.uniqueId, "file": memo.filename,
                    "date": dateFormatter.string(from: memo.date), "source": transcript.source.rawValue,
                    "wordCount": transcript.wordCount, "truncated": truncated, "text": text,
                    "durationSeconds": result.value.durationSeconds, "cached": result.cached]
        }
    )

}
