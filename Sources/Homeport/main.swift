import Foundation

// Everything this process writes (audit and grant logs, organizer state, the
// chat.db / Voice Memos temp copies) is for this user only, however it was
// started: launchd's Umask key covers the agent, this covers stdio clients too.
umask(0o077)

// STEP 0: One-shot permission bootstrap, launched as a real app via `open`.
// Must come before the disclaim re-exec: a disclaimed process has no GUI
// session, and macOS will not raise a TCC prompt for one. See PermissionGrant.
if CommandLine.arguments.contains("--grant") {
    PermissionGrant.run() // never returns
}

// Place lookup for location alarms, run as a child of the daemon (see
// Places.search for why). Touches no TCC-protected data, so it needs neither
// the disclaim re-exec nor a transport.
if CommandLine.arguments.contains(Places.searchFlag) {
    Places.runSearchHelper(arguments: CommandLine.arguments) // never returns
}

// STEP 1: Disclaim TCC responsibility BEFORE touching EventKit/Contacts, so the
// permission grant attaches to this binary rather than the launching app.
Disclaim.reexecIfNeeded()

// STEP 2: Serve MCP until the transport ends.
//
// Transport is chosen by env var, not a flag: Disclaim's POSIX_SPAWN_SETEXEC
// re-exec propagates the environment explicitly, so a var is guaranteed to
// survive it. Note the listener is created AFTER the re-exec above -- binding a
// socket before it would leave it in the discarded first image.
Log.info("starting homeport (pid \(getpid()))")
BridgeQueue.background.async { NotesDatabase.sweepStaleCopies() }
let server = MCPServer()

let env = ProcessInfo.processInfo.environment
var http: HTTPTransport?
if let path = env["HOMEPORT_HTTP_SOCKET"], !path.isEmpty {
    do {
        http = try HTTPTransport(socketPath: path,
                                 allowedUIDs: UnixSocketListener.allowedUIDs(from: env["HOMEPORT_PEER_UIDS"]),
                                 server: server)
    } catch {
        Log.warn("could not listen on \(path): \(error)")
        exit(1)
    }
} else if let raw = env["HOMEPORT_HTTP_PORT"], let port = UInt16(raw) {
    // Fail closed: loopback TCP lets any local user forge the identity headers.
    // install-bridge.sh sets up the socket instead; this is only for a host whose
    // Tailscale can't proxy to one, and only when asked for by name.
    guard env["HOMEPORT_ALLOW_INSECURE_TCP"] == "1" else {
        Log.warn("HOMEPORT_HTTP_PORT is set but loopback TCP is no longer served by default: any local user could "
                 + "forge the caller's identity. Re-run ./deploy/install-bridge.sh (it switches to a Unix socket), or set "
                 + "HOMEPORT_ALLOW_INSECURE_TCP=1 to accept that risk.")
        exit(1)
    }
    guard let h = HTTPTransport(port: port, server: server) else {
        Log.warn("could not bind 127.0.0.1:\(port); is another instance running?")
        exit(1)
    }
    http = h
}

if let http {
    // Live routing, opt-in. Registered before run() parks on dispatchMain(),
    // which is what delivers the notifications.
    var observer: ReminderObserver?
    if ReminderObserver.isEnabled {
        observer = ReminderObserver()
        observer?.start()
    }
    _ = observer
    http.run() // never returns
} else {
    StdioTransport.run(server: server)
}
