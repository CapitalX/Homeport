import Foundation

enum VoiceMemoTools {
    static let all: [Tool] = [listTool, transcriptTool]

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

}
