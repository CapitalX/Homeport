import Foundation

/// Holds the lane until the underlying work returns, even after its caller times out.
/// Recursive so a Notes handler and each of its Apple Events share one reservation.
///
/// A caller may wait for the lane, but only once: a second Notes call from the
/// same caller while its first is still waiting is refused at once, so a retry
/// loop collapses into one queued call instead of a pile behind a stuck Apple
/// Event. Warm-up and nested Apple Events never wait.
final class NotesLane {
    static let busyMessage = "BUSY: Notes is busy, try again in a moment."
    static let stuckMessage = "BUSY: Notes is not responding. Try again in a moment."
    enum Refusal: Error {
        case busy, stuck
        var message: String { self == .stuck ? NotesLane.stuckMessage : NotesLane.busyMessage }
    }
    private let execution = NSRecursiveLock()
    private let stateLock = NSLock()
    private var depth = 0
    private var since: Date?
    private var activeCall: CallDeadline?
    private var lastCallMS: Int?
    private var lastUsed: Date?
    private var waiting = Set<String>()

    /// Immediate admission or BUSY.
    func perform<T>(_ work: () throws -> T) throws -> T {
        try perform(waitingAs: nil, until: nil, work)
    }

    /// Admission now, or after waiting as `caller` until `deadline`.
    func perform<T>(waitingAs caller: String?, until deadline: Date?, _ work: () throws -> T) throws -> T {
        var acquired = execution.try()
        if !acquired {
            stateLock.lock()
            let stuck = activeCall?.remaining == 0
            stateLock.unlock()
            guard !stuck else { throw Refusal.stuck }
        }
        if !acquired, let caller, let deadline, deadline > Date() {
            stateLock.lock()
            let admitted = waiting.insert(caller).inserted
            stateLock.unlock()
            guard admitted else { throw Refusal.busy }
            acquired = execution.lock(before: deadline)
            stateLock.lock()
            waiting.remove(caller)
            stateLock.unlock()
        }
        guard acquired else { throw Refusal.busy }
        stateLock.lock()
        if depth == 0 {
            since = Date()
            activeCall = CallDeadline.current
        }
        depth += 1
        lastUsed = Date()
        stateLock.unlock()
        defer {
            stateLock.lock()
            depth -= 1
            if depth == 0 {
                lastCallMS = Int(Date().timeIntervalSince(since!) * 1000)
                since = nil
                activeCall = nil
            }
            stateLock.unlock()
            execution.unlock()
        }
        return try work()
    }

    /// Whether anything has asked for Notes recently; drives the adaptive warm-up.
    func recordUse() {
        stateLock.lock(); defer { stateLock.unlock() }
        lastUsed = Date()
    }

    func usedWithin(_ seconds: TimeInterval) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastUsed.map { Date().timeIntervalSince($0) < seconds } ?? false
    }

    var status: JSONObject {
        stateLock.lock(); defer { stateLock.unlock() }
        return ["state": since == nil ? "idle" : (activeCall?.remaining == 0 ? "stuck" : "busy"),
                "busySince": since.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
                "lastCallMs": lastCallMS as Any? ?? NSNull(),
                "waiting": waiting.count]
    }
}

/// A monotonic budget shared by admission, completion and the independent timer.
/// Late completions still pass through the guards/cache, but never send a second reply.
final class CallDeadline {
    private let lock = NSLock()
    private let end: DispatchTime
    private var replied = false
    private var started = false
    private var lateHandler: ((JSONObject?) -> Void)?
    private var pendingLate: JSONObject??
    private let parent: CallDeadline?
    private let cancelled: () -> Bool
    let isBackground: Bool
    private let notesLane: NotesLane?
    private let notesOwner: String?
    private static let contextKey = "dev.homeport.callDeadline"

    init(seconds: TimeInterval, parent: CallDeadline? = nil, isBackground: Bool = false,
         notesLane: NotesLane? = nil, notesOwner: String? = nil,
         cancelled: @escaping () -> Bool = { false }) {
        end = min(.now() + seconds, parent?.end ?? .distantFuture)
        self.parent = parent
        self.cancelled = cancelled
        self.isBackground = isBackground || parent?.isBackground == true
        self.notesLane = notesLane
        self.notesOwner = notesOwner
    }

    var remaining: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return end.uptimeNanoseconds > now ? Double(end.uptimeNanoseconds - now) / 1_000_000_000 : 0
    }

    /// A cancel request on this call or any call it runs inside.
    var isCancelled: Bool { cancelled() || parent?.isCancelled == true }

    /// Admission to a lane: false once replied or expired.
    func begin() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !replied && DispatchTime.now() < end
    }

    /// Real work is about to begin (database reads need no Notes lane). Before this, a timeout
    /// reports "did not start" and nothing can be promoted to a job.
    func markStarted() {
        lock.lock(); started = true; lock.unlock()
    }

    func finish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !replied, DispatchTime.now() < end else { return false }
        replied = true
        return true
    }

    /// Returns whether execution started, or nil when another reply won.
    func expire() -> Bool? {
        lock.lock(); defer { lock.unlock() }
        guard !replied else { return nil }
        replied = true
        return started
    }

    /// After a timeout, where the late reply of started work goes (a promoted
    /// job). False when nothing started or a handler is already attached. If
    /// the work finished in the meantime, the handler runs at once.
    func adoptLate(_ handler: @escaping (JSONObject?) -> Void) -> Bool {
        lock.lock()
        guard replied, started, lateHandler == nil else { lock.unlock(); return false }
        if let pending = pendingLate {
            pendingLate = nil
            lock.unlock()
            handler(pending)
            return true
        }
        lateHandler = handler
        lock.unlock()
        return true
    }

    /// The work returned after the reply went out.
    func deliverLate(_ reply: JSONObject?) {
        lock.lock()
        guard let handler = lateHandler else {
            if started { pendingLate = .some(reply) }
            lock.unlock()
            return
        }
        lateHandler = nil
        lock.unlock()
        handler(reply)
    }

    func withContext(_ work: () -> Void) {
        let previous = Self.current
        Thread.current.threadDictionary[Self.contextKey] = self
        defer { Thread.current.threadDictionary[Self.contextKey] = previous }
        work()
    }

    /// Do not start another Apple Event after a transport timeout.
    static var current: CallDeadline? { Thread.current.threadDictionary[contextKey] as? CallDeadline }

    static func check() throws { try current?.checkRemaining() }

    /// Database reads reserve Notes only when they need an Apple Event.
    static func performNotes<T>(_ work: () throws -> T) throws -> T {
        try check()
        let call = current
        let until = call.map { Date().addingTimeInterval(max(0, $0.remaining - 1)) }
        return try (call?.notesLane ?? BridgeQueue.notes).perform(
            waitingAs: call?.notesOwner, until: until) {
                try check()
                return try work()
            }
    }

    func checkRemaining() throws {
        if isCancelled {
            throw ToolError("CANCELLED: This job was cancelled. Work already done was not undone.")
        }
        if DispatchTime.now() >= end {
            throw ToolError("TIMEOUT: Call deadline exceeded. Check the result before retrying a write.")
        }
    }
}

/// Used by BOTH transports. Every tool family runs on its own serial lane
/// (`BridgeQueue.lane(forTool:)`); Notes Apple Events take the reservation lane and
/// the bridge tools run on concurrent workers. Ping never waits for any lane.
final class CallDispatcher {
    static let shared = CallDispatcher()
    let notes: NotesLane
    private let lane: (String) -> DispatchQueue?
    private let workers = DispatchQueue(label: "dev.homeport.calls", attributes: .concurrent)
    private let deadlines = DispatchQueue(label: "dev.homeport.deadlines", attributes: .concurrent)
    let readBudget: TimeInterval
    let writeBudget: TimeInterval
    let jobBudget: TimeInterval

    init(notes: NotesLane = BridgeQueue.notes,
         lane: @escaping (String) -> DispatchQueue? = BridgeQueue.lane(forTool:),
         readBudget: TimeInterval = 15, writeBudget: TimeInterval = 45,
         jobBudget: TimeInterval = Watchdog.ceiling) {
        self.notes = notes
        self.lane = lane
        self.readBudget = readBudget
        self.writeBudget = writeBudget
        self.jobBudget = jobBudget
    }

    /// One queue for every non-Notes tool: the shape tests use to block a lane.
    convenience init(notes: NotesLane, eventKit: DispatchQueue,
                     readBudget: TimeInterval = 15, writeBudget: TimeInterval = 45,
                     jobBudget: TimeInterval = Watchdog.ceiling) {
        self.init(notes: notes, lane: { BridgeQueue.lane(forTool: $0) == nil ? nil : eventKit },
                  readBudget: readBudget, writeBudget: writeBudget, jobBudget: jobBudget)
    }

    func budget(tool: String, arguments: JSONObject = [:]) -> TimeInterval {
        Auth.requiredScopes(forTool: tool, arguments: arguments) == [.read] ? readBudget : writeBudget
    }

    /// `unavailable` builds the reply for a call that missed its deadline:
    /// the fixed Notes refusal (if any), whether work had started, and the deadline itself
    /// so a started read can be adopted as a job.
    func submit(_ msg: JSONObject, caller: String? = nil, work: @escaping () -> JSONObject?,
                backgroundJob: Bool = false,
                cancelled: @escaping () -> Bool = { false },
                beforeStart: @escaping () -> Bool = { true },
                unavailable: @escaping (_ notesMessage: String?, _ started: Bool, _ call: CallDeadline) -> JSONObject,
                completion: @escaping (JSONObject?) -> Void) {
        let tool = msg.string("method") == "tools/call" ? msg.object("params")?.string("name") : nil
        // Metadata and health checks do no application work and never queue behind it.
        guard let tool else { completion(work()); return }
        let isNotes = tool.hasPrefix("notes_")
        let arguments = MCPServer.arguments(in: msg.object("params") ?? [:])
        let databaseRead = tool == "notes_query"
            || (tool == "notes_read" && arguments.bool("html") != true)
            || (tool == "notes_folders" && (arguments.string("action") ?? "list") == "list")
        let parent = CallDeadline.current
        let background = backgroundJob || parent?.isBackground == true
        let seconds = background ? jobBudget
            : budget(tool: tool, arguments: arguments)
        let owner = BridgeTools.owner(caller)
        let call = CallDeadline(seconds: seconds, parent: parent, isBackground: background,
                                notesLane: notes, notesOwner: owner, cancelled: cancelled)
        let timeout = DispatchWorkItem {
            if let started = call.expire() {
                completion(unavailable(isNotes ? NotesLane.busyMessage : nil, started, call))
            }
        }
        deadlines.asyncAfter(deadline: .now() + call.remaining, execute: timeout)
        // Waiting for the Notes lane must leave time to do the work.
        let waitUntil = Date().addingTimeInterval(max(0, call.remaining - 1))
        // Apple Docs indexing admits one crawl on a worker without holding the cache lane.
        let docsIndex = tool == "appledocs_frameworks" && arguments.string("action") == "index"
        let queue = docsIndex ? workers : lane(tool) ?? workers
        queue.async {
            guard call.begin() else { return }
            call.withContext {
                let admittedWork: () -> JSONObject? = {
                    call.markStarted()
                    guard beforeStart() else { return nil }
                    if isNotes { self.notes.recordUse() }
                    return work()
                }
                let reply: JSONObject?
                if isNotes && !databaseRead {
                    do { reply = try self.notes.perform(waitingAs: owner, until: waitUntil, admittedWork) }
                    catch {
                        let message = (error as? NotesLane.Refusal)?.message ?? NotesLane.busyMessage
                        reply = unavailable(message, false, call)
                    }
                } else {
                    reply = admittedWork()
                }
                if call.finish() {
                    timeout.cancel()
                    completion(reply)
                } else {
                    call.deliverLate(reply)
                }
            }
        }
    }
}
