import CryptoKit
import Foundation

/// Replay protection for writes.
///
/// A timed-out write is genuinely ambiguous: the Apple Event may well have
/// landed before the client gave up. That is not hypothetical here — the first
/// Notes call after a daemon start takes ~50s cold while Notes.app launches, and
/// Messages can stall behind an Automation prompt. Without replay protection the
/// only safe client behavior is "never retry, query first and reconcile", which
/// pushes the bridge's problem onto every caller and is easy to get wrong.
///
/// With a client-supplied `idempotencyKey`, a retry of the same key returns the
/// ORIGINAL result instead of performing the write again, so retrying is safe.
///
/// Scope and honest limits:
/// - Applies to mutating tools only. Reads are naturally idempotent.
/// - In memory, so it does not survive a daemon restart. A key replayed after a
///   restart executes again. Persisting it would mean a store that must itself
///   be transactional with the Apple write, which cannot be guaranteed — a
///   durable record of "we did it" that is written after a crash-prone step is
///   its own lie. Bounded memory is the honest version.
/// - A result is only cached when the handler SUCCEEDED. Caching a failure would
///   make a legitimate retry-after-fix return the stale error forever.
/// - Keys belong to the caller that used them. Another node sending the same
///   key gets its own cache slot, never the first caller's result (which could
///   hold data its scopes or NoteGuard would not have shown it).
/// - A key also pins the exact call. The same key with a different tool or
///   different arguments is an error, not a silent no-op that looks like the
///   write happened.
enum Idempotency {

    enum Lookup {
        case miss
        case hit(Any)
        /// The key was used for a different call (tool or arguments).
        case conflict(previousTool: String)
    }

    /// Long enough to cover a client's retry/backoff window, short enough that a
    /// key reused days later for a genuinely new write is not silently swallowed.
    private static let ttl: TimeInterval = 6 * 3600
    private static let maxEntries = 500

    private struct Entry {
        let result: Any
        let at: Date
        let tool: String
        let fingerprint: String
    }

    /// One cache slot per caller. `caller` is the enrolled node name over HTTP
    /// and nil over stdio; the prefixes keep a node named "stdio" apart from it.
    private static func slot(_ key: String, caller: String?) -> String {
        (caller.map { "http:\($0)" } ?? "stdio") + (ShortcutAccess.current?.partition ?? "") + "\u{0}" + key
    }

    /// SHA-256 of the arguments as canonical JSON (sorted keys), so two calls
    /// match only when they asked for exactly the same thing.
    static func fingerprint(_ args: JSONObject) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys]))
            ?? Data(String(describing: args).utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static var store: [String: Entry] = [:]
    private static let lock = NSLock()

    private static var inFlight = Set<String>()

    /// Reserve across lanes so two tools cannot execute the same caller's key.
    static func begin(key: String, caller: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return inFlight.insert(slot(key, caller: caller)).inserted
    }

    static func end(key: String, caller: String?) {
        lock.lock(); defer { lock.unlock() }
        inFlight.remove(slot(key, caller: caller))
    }

    /// The cached result for this caller's key, if it made exactly this call
    /// recently.
    ///
    /// Reusing one key for a different call is a client bug. Returning the old
    /// result would hide it, and running the new call would make the key mean
    /// two things, so it is reported as a conflict.
    static func replay(key: String, tool: String, caller: String?, args: JSONObject) -> Lookup {
        lock.lock(); defer { lock.unlock() }
        let slot = slot(key, caller: caller)
        guard let entry = store[slot] else { return .miss }
        guard Date().timeIntervalSince(entry.at) < ttl else {
            store.removeValue(forKey: slot); return .miss
        }
        guard entry.tool == tool, entry.fingerprint == fingerprint(args) else {
            Log.warn("idempotency: key reused for a different call (\(entry.tool) then \(tool))")
            return .conflict(previousTool: entry.tool)
        }
        return .hit(entry.result)
    }

    static func record(key: String, tool: String, caller: String?, args: JSONObject, result: Any) {
        lock.lock(); defer { lock.unlock() }
        if store.count >= maxEntries {
            // Drop the oldest rather than refusing to record: a full cache must
            // not silently turn replay protection off for new writes.
            let cutoff = store.min { $0.value.at < $1.value.at }
            if let cutoff { store.removeValue(forKey: cutoff.key) }
        }
        store[slot(key, caller: caller)] = Entry(result: result, at: Date(), tool: tool,
                                                 fingerprint: fingerprint(args))
    }

    static var count: Int {
        lock.lock(); defer { lock.unlock() }
        return store.count
    }
}
