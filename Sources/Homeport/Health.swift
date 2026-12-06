import Contacts
import EventKit
import Foundation

/// Actual work across all lanes, retained until it returns even after a timeout.
/// The oldest outstanding call drives the watchdog; another lane cannot clear it.
enum BridgeLoad {
    struct InFlight {
        let tool: String
        let caller: String?
        let started: Date
        /// Set when the call is a background job's.
        let job: String?
    }

    private static let lock = NSLock()
    private static var current: [UUID: InFlight] = [:]
    private static var calls = 0
    private static var errors = 0
    private static let startedAt = Date()

    /// Initialize the lazy timestamp in the serving process, before its first ping.
    static func start() { _ = startedAt }

    @discardableResult
    static func begin(tool: String, caller: String?, job: String? = nil) -> UUID {
        lock.lock(); defer { lock.unlock() }
        let token = UUID()
        current[token] = InFlight(tool: tool, caller: caller, started: Date(), job: job)
        calls += 1
        return token
    }

    static func end(_ token: UUID, isError: Bool) {
        lock.lock(); defer { lock.unlock() }
        current.removeValue(forKey: token)
        if isError { errors += 1 }
    }

    /// Whether a JSON-RPC reply carries a failure: a protocol error, or a tool
    /// result flagged `isError`.
    static func isError(_ reply: JSONObject?) -> Bool {
        guard let reply else { return false }
        if reply["error"] != nil { return true }
        return reply.object("result")?.bool("isError") == true
    }

    /// Run one queued message under the in-flight marker. Only `tools/call` is
    /// tracked: the handshake and discovery methods touch no framework and are
    /// never what a client is stuck behind.
    @discardableResult
    static func track(_ msg: JSONObject, caller: String?, job: String? = nil, _ body: () -> JSONObject?) -> JSONObject? {
        guard msg.string("method") == "tools/call" else { return body() }
        let token = begin(tool: (msg.object("params") ?? [:]).string("name") ?? "?", caller: caller, job: job)
        let reply = body()
        end(token, isError: isError(reply))
        return reply
    }

    static var inFlight: InFlight? { lock.lock(); defer { lock.unlock() }; return current.values.min { $0.started < $1.started } }

    /// The `load` object `bridge_ping` reports.
    static func snapshot(now: Date = Date()) -> JSONObject {
        lock.lock()
        let running = current.values.min { $0.started < $1.started }, callCount = calls, errorCount = errors
        lock.unlock()
        var out: JSONObject = [
            "calls": callCount,
            "errors": errorCount,
            "uptimeSeconds": Int(now.timeIntervalSince(startedAt)),
            "jobs": JobStore.shared.counts()
        ]
        if let running {
            var busy: JSONObject = [
                "tool": running.tool,
                "caller": running.caller ?? "local",
                "seconds": Int(now.timeIntervalSince(running.started))
            ]
            if let job = running.job { busy["job"] = job }
            out["inFlight"] = busy
        }
        return out
    }
}

/// Ends a bridge whose current call has outlived every legitimate deadline.
///
/// Nothing in the daemon can interrupt a thread blocked inside an Apple
/// framework, and KeepAlive only restarts a process that has EXITED -- a wedged
/// one is restarted by nobody. So past the ceiling the process exits on purpose
/// and launchd brings back a working bridge within seconds. The in-flight call
/// is lost either way; the ones queued behind it are what this saves.
enum Watchdog {
    enum Verdict { case fine, warn, exit }

    /// Background jobs share this ceiling; direct calls have shorter deadlines.
    static let ceiling: TimeInterval = 20 * 60
    /// From here on the call is logged as the thing everyone is waiting for.
    static let warnAfter: TimeInterval = 60

    private static let queue = DispatchQueue(label: "dev.homeport.bridge.watchdog")
    private static var timer: DispatchSourceTimer?
    private static var warnedFor: Date?

    static func verdict(age: TimeInterval) -> Verdict {
        if age >= ceiling { return .exit }
        if age >= warnAfter { return .warn }
        return .fine
    }

    static func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { Watchdog.check() }
        t.resume()
        timer = t
    }

    private static func check() {
        guard let call = BridgeLoad.inFlight else { warnedFor = nil; return }
        let age = Date().timeIntervalSince(call.started)
        switch verdict(age: age) {
        case .fine:
            return
        case .warn:
            // Once per call, not once per tick.
            guard warnedFor != call.started else { return }
            warnedFor = call.started
            Log.warn("watchdog: \(call.tool) (\(call.caller ?? "local")) has run for \(Int(age)) s; "
                     + "its lane remains occupied")
        case .exit:
            Log.error("watchdog: \(call.tool) (\(call.caller ?? "local")) has run for \(Int(age)) s, past the "
                      + "\(Int(ceiling)) s ceiling; exiting so launchd restarts the bridge")
            AuditLog.record(tool: call.tool, caller: call.caller,
                            transport: call.caller == nil ? "stdio" : "http",
                            outcome: "watchdog-exit", ms: Int(age * 1000))
            exit(70)
        }
    }
}

/// Keeps the slow first call from ever being a client's call.
///
/// The first Apple Event after a daemon start has to LAUNCH Notes.app, which can
/// take about a minute versus about a second once it is running; the first
/// EventKit and Contacts calls connect to their daemons and load the store. A
/// pass at startup pays those costs before any request arrives, and a pass every
/// ten minutes keeps them paid: Notes relaunched if it was quit, the framework
/// connections alive, the read-guard's protected set fresh. `bridge_ping`
/// reports the last pass as `warm`, so "is the bridge ready" is one call.
///
/// Failure is deliberately tolerated and reported rather than retried -- this is
/// an optimisation, and Notes may simply not be set up on a given machine.
enum KeepWarm {
    static let interval: TimeInterval = 10 * 60

    private static let lock = NSLock()
    private static var running = false
    private static var lastReport: JSONObject = ["state": "never"]
    private static var timer: DispatchSourceTimer?
    private static let stamp = ISO8601DateFormatter()

    /// The `warm` object `bridge_ping` reports.
    static var last: JSONObject { lock.lock(); defer { lock.unlock() }; return lastReport }

    /// One pass now, then one every `interval`. HTTP only: a stdio server lives
    /// exactly as long as one client's session.
    static func start() {
        BridgeQueue.background.async { KeepWarm.pass() }
        let t = DispatchSource.makeTimerSource(queue: BridgeQueue.background)
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { KeepWarm.pass() }
        t.resume()
        timer = t
    }

    /// Notes is relaunched by a timer pass only while someone is using it. The
    /// first pass always warms it (that is the one a client's first call would
    /// otherwise pay); after an hour without a Notes call the ten-minute timer
    /// leaves Notes.app alone until the next real call wakes it.
    static let notesIdleAfter: TimeInterval = 3600
    private static var passes = 0

    /// Warm each framework on its own lane; a Notes stall cannot delay EventKit.
    /// One pass at a time, with actual work visible to the watchdog until it ends.
    static func pass(notesWork: @escaping () throws -> Void = {
        try NotesStore.ping()
        NoteGuard.warm()
    }, frameworkWork: @escaping (String) -> Bool = warmFramework,
       docsWork: @escaping () -> Void = AppleDocsTools.refreshStale) {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        passes += 1
        let warmNotes = passes == 1 || BridgeQueue.notes.usedWithin(notesIdleAfter)
        lastReport = ["state": "running"]
        lock.unlock()

        let started = Date()
        let pending = DispatchGroup()
        let reportLock = NSLock()
        var notes = warmNotes ? "ok" : "skipped (idle)"
        var frameworks: [String] = []
        if warmNotes {
            pending.enter()
            BridgeQueue.background.async {
                let token = BridgeLoad.begin(tool: "keepwarm_notes", caller: nil)
                var failed = false
                do { try BridgeQueue.notes.perform(notesWork) }
                catch {
                    failed = true
                    // Keep health output content-free even when an Apple Event fails.
                    reportLock.lock()
                    notes = "unavailable"
                    reportLock.unlock()
                }
                BridgeLoad.end(token, isError: failed)
                pending.leave()
            }
        }
        // Each framework on the lane that serves it, so warming one never
        // queues behind a call on another.
        for (name, lane) in [("calendar", BridgeQueue.calendar), ("reminders", BridgeQueue.reminders),
                             ("contacts", BridgeQueue.contacts)] {
            pending.enter()
            lane.async {
                let token = BridgeLoad.begin(tool: "keepwarm_\(name)", caller: nil)
                if frameworkWork(name) {
                    reportLock.lock()
                    frameworks.append(name)
                    reportLock.unlock()
                }
                BridgeLoad.end(token, isError: false)
                pending.leave()
            }
        }
        pending.enter()
        BridgeQueue.background.async {
            docsWork()
            pending.leave()
        }
        pending.notify(queue: BridgeQueue.background) {
            reportLock.lock(); defer { reportLock.unlock() }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            Log.info("warm: notes \(notes); \(frameworks.joined(separator: ", ")) in \(ms) ms")
            lock.lock(); defer { lock.unlock() }
            lastReport = ["state": notes == "unavailable" ? "degraded" : "ok",
                          "at": stamp.string(from: started), "ms": ms,
                          "notes": notes, "frameworks": frameworks]
            running = false
        }
    }

    /// Warm one granted framework, without raising a permission prompt.
    /// Returns whether it was granted (and so warmed).
    private static func warmFramework(_ name: String) -> Bool {
        switch name {
        case "calendar" where EKEventStore.authorizationStatus(for: .event) == .fullAccess:
            _ = EventKitStore.shared.store.calendars(for: .event)
            return true
        case "reminders" where EKEventStore.authorizationStatus(for: .reminder) == .fullAccess:
            _ = EventKitStore.reminders.store.calendars(for: .reminder)
            return true
        case "contacts" where CNContactStore.authorizationStatus(for: .contacts) == .authorized:
            _ = ContactsStore.shared.store.defaultContainerIdentifier()
            return true
        default:
            return false
        }
    }
}
