import EventKit
import Foundation

/// Reads a due date (and, rarely, a priority) out of a captured reminder's own
/// words -- "call dentist Thursday 3pm" -- at the moment it is routed.
///
/// **The model proposes; Swift decides.** Relative dates are exactly where a
/// language model is least trustworthy: the Siri front end once turned "Sunday"
/// into a Friday. So the model is asked for the user's *exact words* plus a
/// resolved date, and the answer is only used when all of these hold:
///
/// - the quoted words really occur in the title (no invented dates),
/// - the date is today or later and within a year,
/// - `NSDataDetector`, which does calendar arithmetic deterministically, either
///   finds nothing or lands on the same day.
///
/// Anything else is dropped silently and the reminder is routed without a date,
/// which is where it would have been anyway. The title is never rewritten.
enum DueExtractor {

    struct Extraction: Equatable {
        /// Day-only components for an all-day due, year...minute otherwise.
        let components: DateComponents?
        /// EventKit scale (1 high, 9 low), only when the title says so.
        let priority: Int?
        let when: String?
    }

    /// Off with `"extractDates": false` in llm.json or
    /// `HOMEPORT_EXTRACT_DATES=0`.
    static var isEnabled: Bool {
        if let v = ProcessInfo.processInfo.environment["HOMEPORT_EXTRACT_DATES"] {
            return !["0", "false", "no"].contains(v.lowercased())
        }
        return LocalLLM.fileConfig?.extractDates ?? true
    }

    /// One model call. Returns nil when there is nothing usable; throws only
    /// what `LocalLLM.complete` throws, so callers can tell an outage apart.
    static func extract(title: String, now: Date = Date()) throws -> Extraction? {
        let system = """
        You read ONE reminder title and report any due date or time it states.

        Today is \(dayLine(now)). Time zone: \(TimeZone.current.identifier).

        Reply with JSON only:
        {"when": "<the exact words from the title that state the date/time, or null>",
         "date": "YYYY-MM-DD or null", "time": "HH:mm (24h) or null",
         "priority": "high" | "low" | null}

        Rules:
        - "when" must be copied verbatim from the title. If the title states no date or time, all fields are null.
        - Resolve relative words ("tomorrow", "Thursday", "next week", "the 1st") to the NEXT such date on or after today.
        - A time with no day means today if that time is still ahead, otherwise tomorrow.
        - "priority" is "high" only for words like urgent, asap, important, !!; "low" only for "low priority" or "someday". Otherwise null.
        """
        let raw = try LocalLLM.complete(system: system, user: title, maxTokens: 120,
                                        timeout: 120, temperature: 0)
        guard let obj = LocalLLM.extractJSON(raw) else { return nil }
        return validate(obj, title: title, now: now, detected: detectedDay(in: title))
    }

    // MARK: - Validation (pure, tested)

    static func validate(_ obj: JSONObject, title: String, now: Date,
                         detected: DateComponents?) -> Extraction? {
        let calendar = Calendar.current
        let lowerTitle = title.lowercased()

        var components: DateComponents?
        let when = obj.string("when")?.trimmingCharacters(in: .whitespaces)
        if let when, !when.isEmpty, lowerTitle.contains(when.lowercased()),
           let dateString = obj.string("date") {
            let timeString = obj.string("time")
            let combined = timeString.map { "\(dateString) \($0)" } ?? dateString
            if let comps = DateParse.dueComponents(combined),
               let due = calendar.date(from: comps) {
                let startOfToday = calendar.startOfDay(for: now)
                let limit = calendar.date(byAdding: .day, value: 366, to: startOfToday)!
                let dayMatches = detected.map {
                    $0.year == comps.year && $0.month == comps.month && $0.day == comps.day
                } ?? true
                if due >= startOfToday, due <= limit, dayMatches {
                    components = comps
                }
            }
        }

        var priority: Int?
        switch obj.string("priority")?.lowercased() {
        case "high"?:
            let cues = ["urgent", "asap", "important", "!!", "high priority", "critical"]
            if cues.contains(where: { lowerTitle.contains($0) }) { priority = 1 }
        case "low"?:
            let cues = ["low priority", "someday", "whenever"]
            if cues.contains(where: { lowerTitle.contains($0) }) { priority = 9 }
        default:
            break
        }

        guard components != nil || priority != nil else { return nil }
        return Extraction(components: components, priority: priority,
                          when: components == nil ? nil : when)
    }

    // MARK: - Applying

    /// Write an extraction onto a reminder, never overriding what the user set:
    /// an existing due date or priority wins. Returns the fingerprints to record
    /// in the claim (nil for anything not written). Call on the EventKit queue,
    /// before the save.
    static func apply(_ extraction: Extraction?, to reminder: EKReminder)
        -> (dueSetTo: String?, prioritySetTo: Int?) {
        guard let extraction else { return (nil, nil) }
        var due: String?
        var priority: Int?
        if let comps = extraction.components, reminder.dueDateComponents == nil,
           let claim = claimString(comps) {
            reminder.dueDateComponents = comps
            due = claim
        }
        if let p = extraction.priority, reminder.priority == 0 {
            reminder.priority = p
            priority = p
        }
        return (due, priority)
    }

    /// Extraction for the routing paths: never throws, never blocks a move.
    /// An outage or a bad answer just means no date this time.
    static func bestEffort(title: String) -> Extraction? {
        guard isEnabled else { return nil }
        do {
            return try extract(title: title)
        } catch {
            let reason = (error as? ToolError)?.message ?? error.localizedDescription
            Log.warn("due-date: skipped for \"\(title.prefix(40))\": \(reason.prefix(160))")
            return nil
        }
    }

    // MARK: - Helpers

    /// The deterministic second opinion: the first date NSDataDetector finds,
    /// reduced to a calendar day.
    static func detectedDay(in title: String) -> DateComponents? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
              let match = detector.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let date = match.date else { return nil }
        return Calendar.current.dateComponents([.year, .month, .day], from: date)
    }

    static func dayLine(_ now: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd (EEEE), HH:mm"
        return f.string(from: now)
    }

    /// The ISO string `OrganizerState.reconcile` will compare against. Built
    /// from the same components it reads back, so an all-day due does not
    /// register as a user edit on the next pass.
    static func claimString(_ components: DateComponents) -> String? {
        Calendar.current.date(from: components).map { OrganizerState.iso($0) }
    }
}
