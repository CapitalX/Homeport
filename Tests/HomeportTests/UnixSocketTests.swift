import XCTest
@testable import Homeport

/// The HTTP listener's socket (audit F1): only this user can open it, only the
/// allowed peer uids are served (root, i.e. tailscaled, by default), and it never
/// lands in or replaces something another user could control.
final class UnixSocketTests: XCTestCase {

    private var dir = ""

    override func setUp() {
        // Short: sun_path holds 103 bytes.
        dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("hp-\(UUID().uuidString.prefix(8))")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func mode(_ path: String) -> mode_t {
        var st = stat()
        XCTAssertEqual(lstat(path, &st), 0)
        return st.st_mode & 0o777
    }

    func testPeerUIDsDefaultToRootOnly() {
        XCTAssertEqual(UnixSocketListener.allowedUIDs(from: nil), [0])
        XCTAssertEqual(UnixSocketListener.allowedUIDs(from: ""), [0])
        XCTAssertEqual(UnixSocketListener.allowedUIDs(from: "junk"), [0])
        XCTAssertEqual(UnixSocketListener.allowedUIDs(from: "0, 501"), [0, 501])
    }

    func testCreatesAPrivateDirectoryAndSocket() throws {
        let path = dir + "/bridge.sock"
        try UnixSocketListener(path: path, allowedUIDs: [getuid()]).bind()
        XCTAssertEqual(mode(dir), 0o700)
        XCTAssertEqual(mode(path), 0o600)
    }

    func testRefusesADirectoryOthersCanEnter() throws {
        XCTAssertEqual(mkdir(dir, 0o755), 0)
        chmod(dir, 0o755)
        XCTAssertThrowsError(try UnixSocketListener(path: dir + "/bridge.sock", allowedUIDs: [0]).bind())
    }

    func testRefusesASymlinkedDirectory() throws {
        let real = dir + "-real"
        XCTAssertEqual(mkdir(real, 0o700), 0)
        defer { try? FileManager.default.removeItem(atPath: real) }
        XCTAssertEqual(symlink(real, dir), 0)
        XCTAssertThrowsError(try UnixSocketListener(path: dir + "/bridge.sock", allowedUIDs: [0]).bind())
    }

    func testNeverDeletesSomethingThatIsNotOurOldSocket() throws {
        XCTAssertEqual(mkdir(dir, 0o700), 0)
        let path = dir + "/bridge.sock"
        FileManager.default.createFile(atPath: path, contents: Data("keep me".utf8))
        XCTAssertThrowsError(try UnixSocketListener(path: path, allowedUIDs: [0]).bind())
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "keep me")
    }

    func testReplacesItsOwnStaleSocket() throws {
        let path = dir + "/bridge.sock"
        try UnixSocketListener(path: path, allowedUIDs: [0]).bind()     // an earlier run that died
        XCTAssertNoThrow(try UnixSocketListener(path: path, allowedUIDs: [0]).bind())
    }

    /// Connect, send one request, return what came back ("" when the server
    /// closed without answering).
    private func roundTrip(_ path: String, _ request: String) -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(rc, 0)
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = request.withCString { write(fd, $0, strlen($0)) }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private let post = "POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n"
        + "Content-Length: 2\r\n\r\n{}"

    func testAnAllowedPeerReachesTheBridge() throws {
        let path = dir + "/bridge.sock"
        let http = try HTTPTransport(socketPath: path, allowedUIDs: [getuid()], server: MCPServer())
        http.start()
        // Through the socket, but with no identity headers: the bridge answers, and fails closed.
        XCTAssertTrue(roundTrip(path, post).hasPrefix("HTTP/1.1 401"))
    }

    /// The F1 attack: a same-user process (no TCC grants) forging serve's headers.
    /// Only root (tailscaled) is allowed here, so the kernel-reported peer, us, is
    /// refused before a byte is read; the forged headers never matter.
    func testASameUserProcessIsRefusedEvenWithForgedHeaders() throws {
        let path = dir + "/bridge.sock"
        let http = try HTTPTransport(socketPath: path, allowedUIDs: [0], server: MCPServer())
        http.start()
        let forged = "POST /mcp HTTP/1.1\r\nHost: x\r\nTailscale-User-Login: you@github\r\n"
            + "X-Forwarded-For: 100.64.0.10\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
        XCTAssertEqual(roundTrip(path, forged), "")
    }

    func testTransportNameInPing() {
        XCTAssertEqual(DiagnosticTools.transportName(["HOMEPORT_HTTP_SOCKET": "/x/bridge.sock"]), "http-socket")
        XCTAssertEqual(DiagnosticTools.transportName(["HOMEPORT_HTTP_PORT": "8765"]), "http-tcp")
        XCTAssertEqual(DiagnosticTools.transportName([:]), "stdio")
    }
}
