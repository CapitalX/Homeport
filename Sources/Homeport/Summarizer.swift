import Foundation

/// Turns a transcript into a structured summary using the local model, then
/// renders it as HTML for Apple Notes.
///
/// Long recordings are summarized map-reduce style: the transcript is chunked,
/// each chunk is condensed, and the condensed notes are reduced into the final
/// answer. A long meeting can run to ~10,000 words, more than a small local
/// model's context will take in one pass.
enum Summarizer {

    /// Chunk sizes come from `LocalLLM.budget`, because they depend on which
    /// model answers: ~2,200-word chunks suit Qwen3-14B, but would overflow the
    /// on-device model's ~4K-token window three times over.
    ///
    /// A long recording condensed at the on-device budget still yields ~4,000
    /// words of notes, too many for one final pass, so condensing repeats until
    /// the notes fit. Guarded to a few rounds so a model that condenses badly
    /// cannot loop forever.
    private static let maxCondenseRounds = 3

    // MARK: - Prompts

    private static let systemPrompt = """
    You summarize transcripts of recordings. The transcripts are produced by \
    automatic speech recognition and often garble words, names and technical \
    terms; infer sensibly from context, but NEVER invent facts, names, \
    commitments, dates or citations that are not in the text. \
    When something is unclear, say so rather than guessing. Reply with JSON only.
    """

    /// The extraction prompt is the category's own, from config. Categories are
    /// operator-defined, so the shapes they ask for are too.
    private static func extractionPrompt(for category: RecordingCategory) -> String {
        Categories.definition(for: category)?.extractionPrompt ?? Categories.fallbackPrompt
    }

    // MARK: - Entry point

    static func summarize(transcript: String, category: RecordingCategory,
                          budget: LocalLLM.Budget = LocalLLM.budget,
                          complete: (String, String, Int) throws -> String = {
                              try LocalLLM.complete(system: $0, user: $1, maxTokens: $2)
                          }) throws -> JSONObject {
        var condensed = transcript
        var chunkCount = 1
        var round = 0

        while true {
            let words = condensed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard words.count > budget.singlePassLimit, round < maxCondenseRounds else { break }
            round += 1
            let chunks = chunk(words, budget: budget)
            if round == 1 { chunkCount = chunks.count }
            var notes: [String] = []
            for (index, piece) in chunks.enumerated() {
                let note = try complete(
                    systemPrompt, """
                    This is part \(index + 1) of \(chunks.count) of a longer \(round == 1 ? "transcript" : "set of notes"). \
                    Condense it into dense factual notes: topics discussed, decisions, \
                    commitments, names, numbers, dates, and anything cited. Keep \
                    everything that a final summary would need. Plain prose, no JSON.

                    PART \(index + 1):
                    \(piece.joined(separator: " "))
                    """,
                    budget.mapTokens)
                notes.append("--- part \(index + 1) ---\n" + note.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            condensed = notes.joined(separator: "\n\n")
        }

        let raw = try complete(
            systemPrompt, extractionPrompt(for: category) + "\n\nTRANSCRIPT:\n" + condensed,
            budget.reduceTokens)

        guard var object = LocalLLM.extractJSON(raw) else {
            throw ToolError("The local model did not return usable JSON. First 200 characters: \(raw.prefix(200))")
        }
        object["_chunks"] = chunkCount
        return object
    }

    static func chunk(_ words: [String], budget: LocalLLM.Budget) -> [[String].SubSequence] {
        var out: [[String].SubSequence] = []
        var start = 0
        while start < words.count {
            let end = min(start + budget.chunkWords, words.count)
            out.append(words[start..<end])
            if end == words.count { break }
            start = end - budget.overlapWords
        }
        return out
    }

    // MARK: - Rendering

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func list(_ values: [Any]?) -> String {
        guard let values, !values.isEmpty else { return "" }
        let items = values.compactMap { value -> String? in
            if let s = value as? String { return "<li>\(escape(s))</li>" }
            if let d = value as? JSONObject {
                // point/detail, or task/owner/due
                if let point = d.string("point") {
                    let detail = d.string("detail").map { " — " + escape($0) } ?? ""
                    return "<li><b>\(escape(point))</b>\(detail)</li>"
                }
                if let task = d.string("task") {
                    var trailer: [String] = []
                    if let owner = d.string("owner"), owner.lowercased() != "unspecified" { trailer.append(escape(owner)) }
                    if let due = d.string("due"), due.lowercased() != "unspecified" { trailer.append("due " + escape(due)) }
                    let suffix = trailer.isEmpty ? "" : " <i>(\(trailer.joined(separator: ", ")))</i>"
                    return "<li>\(escape(task))\(suffix)</li>"
                }
            }
            return nil
        }
        return items.isEmpty ? "" : "<ul>" + items.joined() + "</ul>"
    }

    private static func section(_ heading: String, _ body: String) -> String {
        body.isEmpty ? "" : "<h2>\(heading)</h2>" + body
    }

    static func html(_ summary: JSONObject, category: RecordingCategory, subtitle: String) -> String {
        var out = "<p><i>\(escape(subtitle))</i></p>"
        if let text = summary.string("summary") {
            out += section("Summary", "<p>\(escape(text))</p>")
        }
        let sections = Categories.definition(for: category)?.sections ?? Categories.fallbackSections
        for spec in sections {
            out += section(spec.heading, list(summary.array(spec.key)))
        }
        return out
    }
}
