import Contacts
import CoreGraphics
import CReminderKit
import EventKit
import Foundation

enum DiagnosticTools {
    static let all: [Tool] = [pingTool]

    /// Cheap, side-effect-free health probe.
    ///
    /// Exists so a caller can tell three failure modes apart without spending a
    /// real call to find out: the Mac is asleep or the daemon is down (no
    /// response at all), a TCC grant is missing (reported per capability here),
    /// or the arguments were wrong (a normal tool error). Previously all three
    /// looked alike from the client side.
    ///
    /// It also reports the tool count and a payload-shape version, so a client
    /// can detect that the server changed underneath it rather than diffing
    /// response shapes by hand.
    private static let pingTool = Tool(
        name: "bridge_ping",
        description: """
        Health check. No side effects, no writes. Returns server version, tool count, and the \\
        live authorization status of each capability (calendar, reminders, contacts, notes, \\
        messages, voicememos) so a failure can be attributed to a missing grant rather than to \\
        bad arguments or an unreachable Mac. Reports Notes lane state, load, and the last keep-warm pass. \
        Set `warm` true to request a background keep-warm pass; the probe always returns immediately.
        """,
        inputSchema: Schema.object([
            "warm": Schema.boolean("Request a background keep-warm pass without waiting")
        ]),
        handler: { args in
            var capabilities: JSONObject = [
                "calendar": describe(EKEventStore.authorizationStatus(for: .event)),
                "reminders": describe(EKEventStore.authorizationStatus(for: .reminder)),
                "contacts": describeContacts(CNContactStore.authorizationStatus(for: .contacts)),
            ]

            if args.bool("warm") == true {
                BridgeQueue.background.async {
                    KeepWarm.pass()
                }
            }
            capabilities["notes"] = "not probed (warm:true requests background warm-up)"

            // Full Disk Access, which gates Voice Memos and Messages history.
            let fdaOK = (try? MessagesStore.ensureReadable()) != nil
            capabilities["messages"] = fdaOK ? "ok (chat.db readable)" : "unavailable: Full Disk Access not granted"
            capabilities["voicememos"] = FileManager.default.isReadableFile(
                atPath: VoiceMemoStore.recordingsURL.path) ? "ok" : "unavailable: Full Disk Access not granted"
            let policy = Auth.policy()
            capabilities["messagesRead"] = policy.messagesRead.mode.rawValue
                + (policy.messagesRead.fullReadHandles.isEmpty ? "" : " (\(policy.messagesRead.fullReadHandles.count) handle(s) enrolled for full read)")
                + (policy.messagesRead.local ? "; local: true (reserved, no effect yet)" : "")
            capabilities["hiddenNoteFolders"] = "\(policy.hiddenNotes.folders.count) folder(s)"
                + (policy.hiddenNotes.local ? "; local: true (reserved, no effect yet)" : "")
            let roots = FilesPolicy.roots(from: policy.filesRoots)
            capabilities["files"] = roots.isEmpty ? "off (no filesRoots in policy.json)" : "ok (\(roots.count) root(s))"
            capabilities["shortcuts"] = FileManager.default.isExecutableFile(atPath: "/usr/bin/shortcuts")
                ? "ok (shortcuts CLI available)" : "unavailable (shortcuts CLI missing)"
            capabilities["maps"] = "ok (no grant needed; requires network)"
            capabilities["screen"] = CGPreflightScreenCaptureAccess() ? "ok" : "off (Screen Recording not granted)"
            // Groups/sections/tags/subtasks: ReminderKit for writes (a class check, no store opened),
            // the Reminders database (Full Disk Access) for reads.
            let structureDB = (try? FileManager.default.contentsOfDirectory(atPath: RemindersDatabase.storesDirectory.path)) != nil
            capabilities["remindersStructure"] = HPRKProbe().map { "unavailable: ReminderKit \($0)" }
                ?? (structureDB ? "ok" : "writes only: Full Disk Access not granted")
            capabilities["localModel"] = (policy.localModel.isConfigured ? "configured (not wired yet)" : "not configured")
                + (Keychain.hasToken() ? "; token in keychain" : "")

            let dispatcher = CallDispatcher.shared
            return [
                "ok": true,
                "server": "homeport",
                "version": Version.current,
                "payloadVersion": Version.payload,
                "toolCount": Version.toolCount,
                "transport": Self.transportName(ProcessInfo.processInfo.environment),
                "time": ISO8601DateFormatter().string(from: Date()),
                // Relative dates in arguments ("2026-03-01 09:00") are read in this zone.
                "timeZone": TimeZone.current.identifier,
                "capabilities": capabilities,
                "shortcuts": ShortcutAccess.discovery(),
                "idempotencyKeysCached": Idempotency.count,
                "notesLane": BridgeQueue.notes.status,
                "load": BridgeLoad.snapshot(),
                "warm": KeepWarm.last,
                // What a client can plan around, instead of learning it from error text.
                "limits": [
                    "readSeconds": Int(dispatcher.readBudget),
                    "writeSeconds": Int(dispatcher.writeBudget),
                    "jobSeconds": Int(dispatcher.jobBudget),
                    "jobWaitSeconds": JobStore.maxWaitSeconds,
                    "jobRetentionSeconds": Int(JobStore.retention),
                    "idempotencyHours": 6,
                    "batchMaxCalls": BridgeTools.maxBatchCalls,
                    "bulkMaxItems": ReminderTools.bulkMaxItems,
                    "protocolVersions": MCPProtocol.protocolVersions
                ] as JSONObject
            ]
        }
    )

    /// Which listener main.swift picks: "http-socket", "http-tcp" (loopback, insecure) or "stdio".
    static func transportName(_ env: [String: String]) -> String {
        if let p = env["HOMEPORT_HTTP_SOCKET"], !p.isEmpty { return "http-socket" }
        return env["HOMEPORT_HTTP_PORT"] != nil ? "http-tcp" : "stdio"
    }

    private static func describe(_ s: EKAuthorizationStatus) -> String {
        switch s {
        case .fullAccess:    return "ok"
        case .writeOnly:     return "writeOnly (cannot read)"
        case .denied:        return "denied"
        case .restricted:    return "restricted"
        case .notDetermined: return "notDetermined (never granted)"
        @unknown default:    return "unknown(\(s.rawValue))"
        }
    }

    private static func describeContacts(_ s: CNAuthorizationStatus) -> String {
        switch s {
        case .authorized:    return "ok"
        case .denied:        return "denied"
        case .restricted:    return "restricted"
        case .notDetermined: return "notDetermined (never granted)"
        @unknown default:    return "unknown(\(s.rawValue))"
        }
    }
}

/// Version surface, so a client can detect a server change rather than
/// discovering it by diffing response shapes.
enum Version {
    /// The release version. Written only by main's release step (with
    /// server.json's version and CHANGELOG.md); a pull request never edits it,
    /// it adds a change note instead (`scripts/change-notes add`).
    static let current = "1.15.0"
    /// The response-shape version, separate from the release version. Raise it
    /// in the pull request that changes a response SHAPE in a way a client could
    /// notice: a new field, a renamed key, a different truncation contract.
    static let payload = 16
    static var toolCount: Int { MCPServer.registeredToolCount }
}
