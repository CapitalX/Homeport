import XCTest
@testable import Homeport

/// The HTTP front door (audit F2 + F4): only same-host browser pages, JSON bodies
/// only, bounded headers and bodies, a receive deadline, and the caller's
/// identity checked from the headers before any body is waited for.
final class HTTPHardeningTests: XCTestCase {

    private var dir = ""
    private let identity = "Tailscale-User-Login: you@github\r\nX-Forwarded-For: 100.64.0.10\r\n"

    override func setUp() {
        // Short: sun_path holds 103 bytes.
        dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("hh-\(UUID().uuidString.prefix(8))")
    }

    override func tearDown() {
        HTTPTransport.receiveDeadline = 30
        try? FileManager.default.removeItem(atPath: dir)
    }

    // MARK: - Parser

    private func parse(_ s: String) -> HTTPRequest.Parse { HTTPRequest.parse(Data(s.utf8)) }

    private func status(_ p: HTTPRequest.Parse) -> Int? {
        if case .bad(let code, _) = p { return code }
        return nil
    }

    func testANegativeOrSignedContentLengthIsRefusedNotCrashed() {
        XCTAssertEqual(status(parse("POST /mcp HTTP/1.1\r\nContent-Length: -5\r\n\r\n")), 400)
        XCTAssertEqual(status(parse("POST /mcp HTTP/1.1\r\nContent-Length: +5\r\n\r\nhello")), 400)
        XCTAssertEqual(status(parse("POST /mcp HTTP/1.1\r\nContent-Length: 5x\r\n\r\nhello")), 400)
        XCTAssertEqual(status(parse("POST /mcp HTTP/1.1\r\nContent-Length: 99999999999999999999\r\n\r\n")), 400)
    }

    func testOversizedBodiesAreRefusedFromTheHeaders() {
        XCTAssertEqual(status(parse("POST /mcp HTTP/1.1\r\nContent-Length: \(HTTPRequest.maxBodyBytes + 1)\r\n\r\n")), 413)
        if case .incomplete(let head) = parse("POST /mcp HTTP/1.1\r\nContent-Length: \(HTTPRequest.maxBodyBytes)\r\n\r\n") {
            XCTAssertEqual(head?.contentLength, HTTPRequest.maxBodyBytes)
        } else { XCTFail("a body at the limit should be read") }
    }

    func testOversizedHeadersAreRefused() {
        let big = "POST /mcp HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: HTTPRequest.maxHeaderBytes)
        XCTAssertEqual(status(parse(big)), 431)                  // still no end of headers
        XCTAssertEqual(status(parse(big + "\r\n\r\n")), 431)     // complete, but too big
    }

    func testSmugglingShapesAreRefused() {
        XCTAssertEqual(status(parse("POST /mcp HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n{}")), 400)
        XCTAssertEqual(status(parse("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n")), 400)
        // The same length twice is harmless.
        guard case .complete(let r) = parse("POST /mcp HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}") else {
            return XCTFail("repeated identical length should parse")
        }
        XCTAssertEqual(r.body, Data("{}".utf8))
    }

    func testHeadersAreAvailableBeforeTheBody() {
        guard case .incomplete(let head) = parse("POST /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\n{}") else {
            return XCTFail("body not complete yet")
        }
        XCTAssertEqual(head?.method, "POST")
        XCTAssertEqual(head?.contentLength, 10)
        guard case .incomplete(nil) = parse("POST /mcp HTTP/1.1\r\nContent-Le") else { return XCTFail("no head yet") }
    }

    // MARK: - Origin (F2)

    func testOnlyAPageOnThisVeryHostMayCall() {
        let host = "mini.ts.net"
        XCTAssertTrue(HTTPTransport.originAllowed("https://\(host)", host: host))
        XCTAssertTrue(HTTPTransport.originAllowed("https://\(host)", host: host.uppercased() + ":443"))
        // Another tailnet's Funnel site: public, used to pass as "*.ts.net".
        XCTAssertFalse(HTTPTransport.originAllowed("https://evil.ts.net", host: host))
        XCTAssertFalse(HTTPTransport.originAllowed("http://\(host)", host: host))
        XCTAssertFalse(HTTPTransport.originAllowed("https://localhost", host: "localhost"))
        XCTAssertFalse(HTTPTransport.originAllowed("null", host: host))
        XCTAssertFalse(HTTPTransport.originAllowed("https://\(host)", host: nil))
    }

    // MARK: - Over the socket

    private func serve() throws -> (HTTPTransport, String) {
        let path = dir + "/bridge.sock"
        let http = try HTTPTransport(socketPath: path, allowedUIDs: [getuid()], server: MCPServer())
        http.start()
        return (http, path)
    }

    /// Connect, send `request`, return the reply and how long it took.
    private func roundTrip(_ path: String, _ request: String, readTimeout: Int = 10) -> (String, TimeInterval) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(rc, 0)
        var tv = timeval(tv_sec: readTimeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let started = Date()
        _ = request.withCString { write(fd, $0, strlen($0)) }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return (String(decoding: out, as: UTF8.self), Date().timeIntervalSince(started))
    }

    func testAnUnidentifiedCallerIsRefusedBeforeItsBodyArrives() throws {
        let (http, path) = try serve()
        _ = http
        // Promises 1 MB and sends none of it: the 401 comes from the headers alone.
        let (reply, took) = roundTrip(path, "POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n"
                                            + "Content-Length: 1000000\r\n\r\n")
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 401"), reply)
        XCTAssertLessThan(took, 5)
    }

    func testAForeignOriginIsRefused() throws {
        let (http, path) = try serve()
        _ = http
        let (reply, _) = roundTrip(path, "POST /mcp HTTP/1.1\r\nHost: me.ts.net\r\nOrigin: https://evil.ts.net\r\n"
                                         + identity + "Content-Type: application/json\r\nContent-Length: 2\r\n\r\n{}")
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 403"), reply)
    }

    func testANonJSONBodyIsRefused() throws {
        let (http, path) = try serve()
        _ = http
        // text/plain is what a cross-site page can send without a preflight.
        let (reply, _) = roundTrip(path, "POST /mcp HTTP/1.1\r\nHost: x\r\n" + identity
                                         + "Content-Type: text/plain\r\nContent-Length: 2\r\n\r\n{}")
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 415"), reply)
    }

    func testANegativeContentLengthGetsA400AndTheBridgeLivesOn() throws {
        let (http, path) = try serve()
        _ = http
        let (reply, _) = roundTrip(path, "POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Length: -5\r\n\r\n")
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 400"), reply)
        let (again, _) = roundTrip(path, "GET /mcp HTTP/1.1\r\nHost: x\r\n\r\n")
        XCTAssertTrue(again.hasPrefix("HTTP/1.1 405"), again)
    }

    func testASlowRequestGetsA408AtTheDeadline() throws {
        HTTPTransport.receiveDeadline = 1
        let (http, path) = try serve()
        _ = http
        // Headers never finish.
        let (reply, took) = roundTrip(path, "POST /mcp HTTP/1.1\r\nHost: x\r\n")
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 408"), reply)
        XCTAssertLessThan(took, 9)
    }
}
