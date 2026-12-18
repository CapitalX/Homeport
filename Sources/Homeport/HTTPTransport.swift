import Foundation
import Network

/// MCP over Streamable HTTP, for tailnet clients.
///
/// Listens on a **Unix domain socket** (`HOMEPORT_HTTP_SOCKET`) that only this
/// user can open, and serves only connections whose kernel-reported peer is an
/// allowed uid (root: `tailscaled`). See `UnixSocketListener`. `tailscale serve`
/// fronts it with a real TLS cert, so the only way in is over WireGuard from an
/// authenticated tailnet node, and the identity headers can only come from serve.
///
/// Loopback TCP (`HOMEPORT_HTTP_PORT`) is still there for hosts whose Tailscale
/// can't proxy to a socket, but only with `HOMEPORT_ALLOW_INSECURE_TCP=1`:
/// `127.0.0.1` is open to every local user, and any of them could forge the
/// identity headers (see `TailnetIdentity`).
///
/// Everything about the connection is decided here: the socket, size limits,
/// Origin, Content-Type, the caller's identity and its scopes. A POST that
/// passes goes to the MCP Swift SDK's stateless Streamable HTTP transport
/// (`HTTPEndpoint`), which answers it: application/json, or an event stream
/// when the call reports progress and the client accepts one. No session and
/// no server-initiated stream:
///   POST   /mcp  → the SDK; tools/call into the shared chokepoint
///   GET    /mcp  → 405 (the spec permits declining to offer SSE)
///   DELETE /mcp  → 204
///   /admin…      → the settings page and its two JSON calls (`Admin`), for
///                  enrolled nodes holding the `admin` scope; no tool reaches it
///
/// Connections dispatch through the shared lane/deadline layer after authorization.
final class HTTPTransport {

    private let server: MCPServer
    private let endpoint: HTTPEndpoint
    private let listener: Listener
    private enum Listener {
        case tcp(NWListener, NWEndpoint.Port)
        case unix(UnixSocketListener)
    }
    private let acceptQueue = DispatchQueue(label: "dev.homeport.bridge.accept")

    /// The socket listener. Throws (with a reason to log) rather than serve from
    /// a directory or path someone else could control.
    init(socketPath: String, allowedUIDs: Set<uid_t>, server: MCPServer) throws {
        self.server = server
        self.endpoint = HTTPEndpoint(engine: server)
        let l = UnixSocketListener(path: socketPath, allowedUIDs: allowedUIDs)
        try l.bind()
        self.listener = .unix(l)
    }

    /// Loopback TCP. Insecure on a shared Mac: see the type's doc comment.
    init?(port rawPort: UInt16, server: MCPServer) {
        guard let p = NWEndpoint.Port(rawValue: rawPort) else { return nil }
        self.server = server
        self.endpoint = HTTPEndpoint(engine: server)

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Loopback only. This is the security boundary, not a default.
        //
        // The port comes from requiredLocalEndpoint, NOT from NWListener's `on:`
        // argument -- passing both conflicts and the initializer throws.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: p)

        do {
            self.listener = .tcp(try NWListener(using: params), p)
        } catch {
            Log.warn("http: could not create listener on 127.0.0.1:\(rawPort): \(error)")
            return nil
        }
    }

    func run() -> Never {
        start()
        // A broken policy used to surface on the first request, as a 403 with
        // the reason in the log. Load it now so the log says so at boot.
        _ = Auth.policy()
        // Notes, EventKit and Contacts before anyone asks for them, and again
        // every ten minutes; a call stuck past every deadline ends the process
        // so launchd restarts it. See `KeepWarm` and `Watchdog`.
        KeepWarm.start()
        Watchdog.start()

        dispatchMain()
    }

    /// Start accepting without parking the thread (tests drive this directly).
    func start() {
        switch listener {
        case .tcp(let l, let port):
            l.newConnectionHandler = { [weak self] conn in
                guard let self else { return }
                self.receive(NWConn(conn, queue: self.acceptQueue), buffer: Data())
            }
            l.stateUpdateHandler = { state in
                switch state {
                case .ready:  Log.warn("http: listening on 127.0.0.1:\(port) (INSECURE: any local user can forge identity)")
                case .failed(let e): Log.warn("http: listener failed: \(e)"); exit(1)
                default: break
                }
            }
            l.start(queue: acceptQueue)
        case .unix(let l):
            Log.info("http: listening on Unix socket (peers: uid \(l.allowedUIDs.sorted()))")
            l.start { [weak self] fd, _ in
                self?.receive(SocketConn(fd), buffer: Data())
            }
        }
    }

    /// The whole request (headers and body) must arrive within this, or the
    /// connection gets a 408. Complete calls then get their own execution budget.
    /// (A var for tests.)
    static var receiveDeadline: TimeInterval = 30

    /// Accumulate until headers plus the full Content-Length body have arrived.
    ///
    /// Everything that needs only the headers (size limits, Origin, method,
    /// Content-Type, the caller's identity) is decided as soon as they are in,
    /// before a byte of body is waited for: an unenrolled or forged caller can't
    /// make the bridge buffer anything (audit F4).
    private func receive(_ conn: HTTPConn, buffer: Data, state: ReceiveState? = nil) {
        let state = state ?? startDeadline(conn)
        conn.receive { [weak self] chunk, done, error in
            guard let self, state.isReading else { return }   // the deadline already answered
            var buf = buffer
            if let chunk { buf.append(chunk) }

            if let error {
                Log.warn("http: receive error: \(error)")
                if state.stop() { conn.close() }
                return
            }

            switch HTTPRequest.parse(buf) {
            case .bad(let status, let message):
                if state.stop() { self.respond(conn, status: status, json: ["error": message]) }
            case .complete(let request):
                if state.stop() { self.handle(request, on: conn) }
            case .incomplete(let head):
                if let head, state.checkHeadOnce(), case .reply(let status, let json) = self.screen(head) {
                    if state.stop() { self.respond(conn, status: status, json: json) }
                    return
                }
                if done {
                    if state.stop() { conn.close() }
                    return
                }
                self.receive(conn, buffer: buf, state: state) // incomplete; keep reading
            }
        }
    }

    private func startDeadline(_ conn: HTTPConn) -> ReceiveState {
        let state = ReceiveState()
        acceptQueue.asyncAfter(deadline: .now() + Self.receiveDeadline) { [weak self] in
            guard state.stop() else { return }
            conn.stopReading()   // a blocked read would hold the reply back
            self?.respond(conn, status: 408, json: ["error": "The request did not arrive within \(Int(Self.receiveDeadline)) s."])
        }
        return state
    }

    /// What the headers alone decide: answer now, or a POST from this caller
    /// that may go on to its body.
    enum Screening {
        case reply(Int, JSONObject?)
        case post(TailnetIdentity.Caller)
        /// The settings page: identity resolved, scope checked later by `Admin`.
        case admin(TailnetIdentity.Caller)
    }

    func screen(_ head: HTTPRequest.Head) -> Screening {
        // Guard against DNS rebinding and cross-site POSTs, which the MCP spec
        // calls out explicitly: a browser on some page must not be able to
        // drive this (audit F2).
        if let origin = head.header("origin"), !Self.originAllowed(origin, host: head.header("host")) {
            return .reply(403, ["error": "Origin not allowed: \(origin)"])
        }

        if Admin.handles(head.path) {
            guard let caller = TailnetIdentity.resolve(
                    userLogin: head.header("tailscale-user-login"),
                    forwardedFor: head.header("x-forwarded-for")) else {
                return .reply(401, ["error": "No Tailscale identity on this request."])
            }
            switch head.method {
            case "GET":
                return .admin(caller)
            case "POST":
                // A browser always sends Origin on a fetch POST; its absence or
                // another host means the request did not come from this page.
                guard let origin = head.header("origin"), Self.originAllowed(origin, host: head.header("host")) else {
                    return .reply(403, ["error": "Settings changes must come from the settings page itself."])
                }
                let mediaType = (head.header("content-type") ?? "").split(separator: ";").first
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
                guard mediaType == "application/json" else {
                    return .reply(415, ["error": "POST JSON with Content-Type: application/json."])
                }
                return .admin(caller)
            default:
                return .reply(405, ["error": "Method not allowed: \(head.method)"])
            }
        }

        guard head.path.hasPrefix("/mcp") else {
            return .reply(404, ["error": "Not found. The MCP endpoint is /mcp."])
        }

        switch head.method {
        case "GET":
            // No SSE stream on offer; the spec allows saying so.
            return .reply(405, ["error": "This server does not offer an SSE stream. POST JSON-RPC to /mcp."])
        case "DELETE":
            return .reply(204, nil)
        case "POST":
            break
        default:
            return .reply(405, ["error": "Method not allowed: \(head.method)"])
        }

        // Identity comes from headers `tailscale serve` overwrites, not from a
        // shared secret. Their absence means the request did not arrive through
        // serve, which is the only supported route in.
        guard let caller = TailnetIdentity.resolve(
                userLogin: head.header("tailscale-user-login"),
                forwardedFor: head.header("x-forwarded-for")) else {
            return .reply(401, ["error":
                "No Tailscale identity on this request. Reach this service through its "
                + "`tailscale serve` HTTPS endpoint from a tailnet device, not by "
                + "connecting to this port directly."])
        }

        // A browser may send text/plain, form or multipart bodies cross-site
        // without asking first (a CORS "simple request"); application/json makes
        // it ask, and that OPTIONS preflight gets a 405. MCP clients send JSON.
        let mediaType = (head.header("content-type") ?? "").split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        guard mediaType == "application/json" else {
            return .reply(415, ["error": "POST a JSON-RPC body with Content-Type: application/json."])
        }
        return .post(caller)
    }

    private func handle(_ req: HTTPRequest, on conn: HTTPConn) {
        let caller: TailnetIdentity.Caller
        switch screen(req.head) {
        case .reply(let status, let json): return respond(conn, status: status, json: json)
        case .admin(let c):
            Admin.handle(req, caller: c) { [self] status, body, type in
                respond(conn, status: status, body: body, contentType: type)
            }
            return
        case .post(let c): caller = c
        }

        guard let parsed = (try? JSONSerialization.jsonObject(with: req.body)) as? JSONObject else {
            return respond(conn, status: 400, json: [
                "jsonrpc": "2.0", "id": NSNull(),
                "error": ["code": -32700, "message": "Parse error: body was not valid JSON."]
            ])
        }
        let msg: JSONObject
        do {
            msg = try Self.gate(parsed, as: caller)
        } catch let denial as Auth.Denial {
            Log.warn("http: \(Auth.nodeName(for: caller) ?? caller.address) denied — \(denial.message)")
            return respond(conn, status: denial.status, json: ["error": denial.message])
        } catch {
            return respond(conn, status: 403, json: ["error": "\(error)"])
        }

        let method = msg.string("method") ?? ""
        let toolName = (msg.object("params") ?? [:]).string("name")
        Log.info("http: \(Auth.nodeName(for: caller) ?? caller.address) (\(caller.label)) → \(method)\(toolName.map { " \($0)" } ?? "")")

        // The SDK gets the message Auth checked, re-serialized from that same
        // parse: a body with duplicate keys cannot pass the scope check as one
        // call and then run as another under a different parser.
        guard let body = try? JSONSerialization.data(withJSONObject: msg) else {
            return respond(conn, status: 400, json: ["error": "The request could not be re-encoded."])
        }
        let endpoint = self.endpoint
        let path = req.head.path
        let headers = req.head.headers
        Task { [self] in
            let reply = await MCPProtocol.serveHTTP(endpoint, path: path, headers: headers, body: body)
            respond(conn, status: reply.status, body: reply.body, headers: reply.headers)
        }
    }

    /// The scope check for one MCP message, on what the SDK will run: a string
    /// `arguments` is read as its object first, so the check sees the arguments
    /// the tool will. Returns the message to hand on; throws `Auth.Denial`.
    static func gate(_ parsed: JSONObject, as caller: TailnetIdentity.Caller,
                     policy: Auth.Policy = Auth.policy()) throws -> JSONObject {
        let msg = MCPProtocol.normalized(parsed) ?? parsed
        try Auth.authorize(msg, as: caller, policy: policy)
        return msg
    }

    /// MCP clients send no Origin at all, so a request without one is fine. One
    /// that has an Origin came from a browser page, and only a page on this very
    /// host may call it. Any `*.ts.net` used to pass, which included Tailscale
    /// Funnel sites on other people's tailnets: public pages (audit F2).
    static func originAllowed(_ origin: String, host: String?) -> Bool {
        guard let url = URL(string: origin), url.scheme?.lowercased() == "https",
              let originHost = url.host?.lowercased(), originHost.hasSuffix(".ts.net"),
              let host = host?.lowercased() else { return false }
        let bareHost = host.split(separator: ":").first.map(String.init) ?? host
        return originHost == bareHost
    }

    private func respond(_ conn: HTTPConn, status: Int, json: JSONObject?) {
        respond(conn, status: status, body: json.map(JSON.line), contentType: json == nil ? nil : "application/json")
    }

    /// A response the SDK built: its own headers, with framing set here.
    private func respond(_ conn: HTTPConn, status: Int, body: Data, headers: [String: String]) {
        let framing: Set<String> = ["content-length", "connection", "transfer-encoding", "content-type"]
        let extra = headers.filter { name, value in
            !framing.contains(name.lowercased())
                && !(name + value).contains(where: { $0 == "\r" || $0 == "\n" })
        }
        let type = headers.first { $0.key.lowercased() == "content-type" }?.value
        respond(conn, status: status, body: body.isEmpty ? nil : body,
                contentType: body.isEmpty ? nil : (type ?? "application/json"), extraHeaders: extra)
    }

    private func respond(_ conn: HTTPConn, status: Int, body: Data?, contentType: String?,
                         extraHeaders: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        let bodyData = body ?? Data()
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        for (name, value) in extraHeaders.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        // The settings page is the one HTML this server serves: never framed,
        // never scripted from elsewhere.
        if contentType?.hasPrefix("text/html") == true {
            head += "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline' https://fonts.googleapis.com; "
                + "font-src https://fonts.gstatic.com; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'\r\n"
            head += "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n"
        }
        head += "Content-Length: \(bodyData.count)\r\n"
        head += "Connection: close\r\n\r\n"

        var out = Data(head.utf8)
        out.append(bodyData)
        conn.send(out)
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 406: return "Not Acceptable"
        case 408: return "Request Timeout"
        case 413: return "Content Too Large"
        case 415: return "Unsupported Media Type"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default:  return "Error"
        }
    }
}

/// Who answers a connection still being read: the request, or the deadline.
/// Exactly one `stop()` wins; the loser does nothing.
final class ReceiveState {
    private let lock = NSLock()
    private var reading = true
    private var headChecked = false

    var isReading: Bool { lock.lock(); defer { lock.unlock() }; return reading }

    /// True for the first caller only.
    func stop() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard reading else { return false }
        reading = false
        return true
    }

    /// True the first time only: the headers are screened once, not per chunk.
    func checkHeadOnce() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !headChecked else { return false }
        headChecked = true
        return true
    }
}

/// One accepted client, from either listener: read chunks, then one reply and close.
protocol HTTPConn: AnyObject {
    func receive(_ handler: @escaping (Data?, Bool, Error?) -> Void)
    /// Send the whole reply, then close.
    func send(_ data: Data)
    func close()
    /// Wake a read that is waiting on the peer, so a reply can go out now.
    func stopReading()
}

final class NWConn: HTTPConn {
    private let conn: NWConnection
    init(_ conn: NWConnection, queue: DispatchQueue) {
        self.conn = conn
        conn.start(queue: queue)
    }
    func receive(_ handler: @escaping (Data?, Bool, Error?) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { chunk, _, done, error in handler(chunk, done, error) }
    }
    func send(_ data: Data) {
        conn.send(content: data, completion: .contentProcessed { [conn] _ in conn.cancel() })
    }
    func close() { conn.cancel() }
    func stopReading() {}   // reads are callbacks here; nothing is blocked
}

/// A connection accepted on the Unix socket. Blocking reads and writes on its own
/// serial queue, bounded by a per-read/write timeout so a silent peer can't hold
/// it forever.
final class SocketConn: HTTPConn {
    static let timeoutSeconds = 30
    private let fd: Int32
    private let queue = DispatchQueue(label: "dev.homeport.bridge.conn")
    private let lock = NSLock()   // `closed` and the fd: stopReading comes from another queue
    private var closed = false

    init(_ fd: Int32) {
        self.fd = fd
        var tv = timeval(tv_sec: Self.timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    func receive(_ handler: @escaping (Data?, Bool, Error?) -> Void) {
        queue.async { [self] in
            guard !closed else { return }
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            let n = read(fd, &buf, buf.count)
            if n > 0 { handler(Data(buf[0..<n]), false, nil) }
            else if n == 0 { handler(nil, true, nil) }
            else { handler(nil, false, POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
        }
    }

    func send(_ data: Data) {
        queue.async { [self] in
            guard !closed else { return }
            data.withUnsafeBytes { raw in
                var off = 0
                while off < raw.count {
                    let n = write(fd, raw.baseAddress! + off, raw.count - off)
                    if n <= 0 { break }
                    off += n
                }
            }
            shut()
        }
    }

    func close() { queue.async { [self] in shut() } }

    /// Ends the read side only: the blocked read() returns 0 at once and the
    /// queued reply can still be written. Never after close, when the fd number
    /// may already belong to another connection.
    func stopReading() {
        lock.lock(); defer { lock.unlock() }
        if !closed { shutdown(fd, SHUT_RD) }
    }

    private func shut() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }
}

/// Just enough HTTP/1.1 to serve one JSON-RPC endpoint, with hard limits: it
/// never buffers more than `maxHeaderBytes` of headers or `maxBodyBytes` of body
/// (audit F4).
struct HTTPRequest {
    static let maxHeaderBytes = 16 * 1024
    static let maxBodyBytes = 4 * 1024 * 1024

    /// The request line and headers, available before the body has arrived.
    struct Head {
        let method: String
        let path: String
        let headers: [String: String]   // lowercased names
        let contentLength: Int

        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    enum Parse {
        /// Keep reading; `head` is set once the headers are complete.
        case incomplete(head: Head?)
        case complete(HTTPRequest)
        /// Answer with this status and close.
        case bad(Int, String)
    }

    let head: Head
    let body: Data

    var method: String { head.method }
    var path: String { head.path }
    var headers: [String: String] { head.headers }
    func header(_ name: String) -> String? { head.header(name) }

    static func parse(_ buffer: Data) -> Parse {
        guard let sep = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maxHeaderBytes
                ? .bad(431, "Request headers are over \(maxHeaderBytes / 1024) KB.") : .incomplete(head: nil)
        }
        guard sep.lowerBound - buffer.startIndex <= maxHeaderBytes else {
            return .bad(431, "Request headers are over \(maxHeaderBytes / 1024) KB.")
        }
        guard let text = String(data: buffer[..<sep.lowerBound], encoding: .utf8) else {
            return .bad(400, "Request headers are not UTF-8.")
        }

        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return .bad(400, "Malformed request line.") }

        var h: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // Two different lengths is how request smuggling starts: refuse.
            if name == "content-length", let seen = h[name], seen != value {
                return .bad(400, "Conflicting Content-Length headers.")
            }
            h[name] = value
        }

        if h["transfer-encoding"] != nil {
            return .bad(400, "Chunked or encoded bodies aren't supported; send a Content-Length.")
        }
        var length = 0
        if let raw = h["content-length"] {
            // Digits only: Int() would take "+5", and "-5" used to crash the parser.
            guard !raw.isEmpty, raw.count <= 10, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(raw) else {
                return .bad(400, "Content-Length must be a plain number.")
            }
            guard n <= maxBodyBytes else {
                return .bad(413, "Request bodies are limited to \(maxBodyBytes / (1024 * 1024)) MB.")
            }
            length = n
        }

        let head = Head(method: String(requestLine[0]).uppercased(), path: String(requestLine[1]),
                        headers: h, contentLength: length)
        let bodyStart = sep.upperBound
        guard buffer.endIndex - bodyStart >= length else { return .incomplete(head: head) }
        return .complete(HTTPRequest(head: head, body: buffer.subdata(in: bodyStart..<(bodyStart + length))))
    }

    /// The complete request in `buffer`, or nil when it isn't complete or valid.
    init?(_ buffer: Data) {
        guard case .complete(let r) = Self.parse(buffer) else { return nil }
        self = r
    }

    private init(head: Head, body: Data) {
        self.head = head
        self.body = body
    }
}
