import Foundation

/// Holds the lane until the underlying work returns, even after its caller times out.
/// Recursive so a Notes handler and each of its Apple Events share one reservation.
final class NotesLane {
    static let busyMessage = "BUSY: Notes is busy, try again in a moment."
    private let execution = NSRecursiveLock()
    private let stateLock = NSLock()
    private var depth = 0
    private var since: Date?
    private var lastCallMS: Int?

    func perform<T>(_ work: () throws -> T) throws -> T {
        guard execution.try() else { throw ToolError(Self.busyMessage) }
        stateLock.lock()
        if depth == 0 { since = Date() }
        depth += 1
        stateLock.unlock()
        defer {
            stateLock.lock()
            depth -= 1
            if depth == 0 {
                lastCallMS = Int(Date().timeIntervalSince(since!) * 1000)
                since = nil
            }
            stateLock.unlock()
            execution.unlock()
        }
        return try work()
    }

    var status: JSONObject {
        stateLock.lock(); defer { stateLock.unlock() }
        return ["state": since == nil ? "idle" : "busy",
                "busySince": since.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
                "lastCallMs": lastCallMS as Any? ?? NSNull()]
    }
}

/// A monotonic budget shared by admission, completion and the independent timer.
/// Late completions still pass through the guards/cache, but never send a second reply.
final class CallDeadline {
    private let lock = NSLock()
    private let end: DispatchTime
    private var replied = false
    private var started = false
    let isBackground: Bool
    private static let contextKey = "dev.homeport.callDeadline"

    init(seconds: TimeInterval, parent: CallDeadline? = nil, isBackground: Bool = false) {
        end = min(.now() + seconds, parent?.end ?? .distantFuture)
        self.isBackground = isBackground || parent?.isBackground == true
    }

    var remaining: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return end.uptimeNanoseconds > now ? Double(end.uptimeNanoseconds - now) / 1_000_000_000 : 0
    }

    func begin() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !replied, DispatchTime.now() < end else { return false }
        started = true
        return true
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

    func withContext(_ work: () -> Void) {
        let previous = Self.current
        Thread.current.threadDictionary[Self.contextKey] = self
        defer { Thread.current.threadDictionary[Self.contextKey] = previous }
        work()
    }

    /// Do not start another Apple Event or summary write after a transport timeout.
    static var current: CallDeadline? { Thread.current.threadDictionary[contextKey] as? CallDeadline }

    static func check() throws { try current?.checkRemaining() }

    func checkRemaining() throws {
        if DispatchTime.now() >= end {
            throw ToolError("TIMEOUT: Call deadline exceeded. Check the result before retrying a write.")
        }
    }
}

/// Used by BOTH transports. EventKit and its observer keep their existing queue;
/// Notes and summary work cannot occupy it. Ping never waits for either lane.
final class CallDispatcher {
    static let shared = CallDispatcher()
    let notes: NotesLane
    private let eventKit: DispatchQueue
    private let summaries = DispatchQueue(label: "dev.homeport.summaries")
    private let workers = DispatchQueue(label: "dev.homeport.calls", attributes: .concurrent)
    private let deadlines = DispatchQueue(label: "dev.homeport.deadlines", attributes: .concurrent)
    let readBudget: TimeInterval
    let writeBudget: TimeInterval
    let jobBudget: TimeInterval

    init(notes: NotesLane = BridgeQueue.notes, eventKit: DispatchQueue = BridgeQueue.eventKit,
         readBudget: TimeInterval = 15, writeBudget: TimeInterval = 45,
         jobBudget: TimeInterval = Watchdog.ceiling) {
        self.notes = notes
        self.eventKit = eventKit
        self.readBudget = readBudget
        self.writeBudget = writeBudget
        self.jobBudget = jobBudget
    }

    func budget(tool: String, arguments: JSONObject = [:]) -> TimeInterval {
        Auth.requiredScopes(forTool: tool, arguments: arguments) == [.read] ? readBudget : writeBudget
    }

    func submit(_ msg: JSONObject, work: @escaping () -> JSONObject?,
                backgroundJob: Bool = false,
                beforeStart: @escaping () -> Bool = { true },
                unavailable: @escaping (_ notes: Bool, _ started: Bool) -> JSONObject,
                completion: @escaping (JSONObject?) -> Void) {
        let tool = msg.string("method") == "tools/call" ? msg.object("params")?.string("name") : nil
        // Metadata and health checks do no application work and never queue behind it.
        guard let tool else { completion(work()); return }
        let isNotes = tool.hasPrefix("notes_")
        let parent = CallDeadline.current
        let background = backgroundJob || parent?.isBackground == true
        let seconds = background ? jobBudget
            : budget(tool: tool, arguments: MCPServer.arguments(in: msg.object("params") ?? [:]))
        let call = CallDeadline(seconds: seconds, parent: parent, isBackground: background)
        let timeout = DispatchWorkItem {
            if let started = call.expire() { completion(unavailable(isNotes, started)) }
        }
        deadlines.asyncAfter(deadline: .now() + call.remaining, execute: timeout)
        // Orchestration waits on child replies without occupying a framework lane.
        let queue = isNotes || tool.hasPrefix("bridge_") ? workers
            : ((tool == "voicememos_summarize" || tool == "messages_needs_reply") ? summaries : eventKit)
        queue.async {
            guard call.begin() else { return }
            call.withContext {
                let admittedWork: () -> JSONObject? = {
                    guard beforeStart() else { return nil }
                    return work()
                }
                let reply: JSONObject?
                if isNotes {
                    do { reply = try self.notes.perform(admittedWork) }
                    catch { reply = unavailable(true, false) }
                } else {
                    reply = admittedWork()
                }
                if call.finish() {
                    timeout.cancel()
                    completion(reply)
                }
            }
        }
    }
}
