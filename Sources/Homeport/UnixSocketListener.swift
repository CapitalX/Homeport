import Foundation

/// The HTTP listener's socket: a Unix domain socket that only this user and
/// root can open, and whose callers are checked by the kernel, not by headers.
///
/// Why not loopback TCP: `127.0.0.1` is open to every local user, and the caller's
/// identity comes from headers (`TailnetIdentity`), so any local process (another
/// macOS user, or a same-user tool without the bridge's TCC grants) could forge
/// them and act as an enrolled device. Here:
///   - the socket lives in a `0700` directory owned by this user and is itself
///     `0600`, so no other user can connect at all;
///   - every accepted connection's peer is read with `LOCAL_PEERCRED`, and only
///     the allowed uids (default: root, which is what `tailscaled` runs as) are
///     served. A same-user process can open the socket but is refused.
///
/// `tailscale serve --bg --https=443 unix:<path>` proxies to it (macOS, the
/// standalone tailscaled; serve has supported `unix:` targets since 1.66).
final class UnixSocketListener {

    struct SetupError: Error, CustomStringConvertible {
        let description: String
    }

    /// Who is on the other end of an accepted connection, from the kernel.
    struct Peer {
        let uid: uid_t
        let pid: pid_t

        static func of(_ fd: Int32) -> Peer? {
            var cred = xucred()
            var len = socklen_t(MemoryLayout<xucred>.size)
            guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &len) == 0,
                  cred.cr_version == UInt32(XUCRED_VERSION) else { return nil }
            var pid: pid_t = 0
            var plen = socklen_t(MemoryLayout<pid_t>.size)
            if getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &plen) != 0 { pid = 0 }
            return Peer(uid: cred.cr_uid, pid: pid)
        }

        /// For the log line on a refusal: which program tried.
        var program: String {
            guard pid > 0 else { return "?" }
            var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : "?"
        }
    }

    let path: String
    let allowedUIDs: Set<uid_t>
    private var fd: Int32 = -1

    init(path: String, allowedUIDs: Set<uid_t>) {
        self.path = path
        self.allowedUIDs = allowedUIDs
    }

    /// `HOMEPORT_PEER_UIDS` ("0" unless set): uids whose connections are served.
    static func allowedUIDs(from raw: String?) -> Set<uid_t> {
        let parsed = (raw ?? "").split(separator: ",")
            .compactMap { uid_t($0.trimmingCharacters(in: .whitespaces)) }
        return parsed.isEmpty ? [0] : Set(parsed)
    }

    /// Create the socket's directory if needed, then insist it is a real
    /// directory (not a symlink), owned by us, and closed to group and others.
    /// Anything else could let another user swap the socket for their own.
    static func prepareDirectory(_ dir: String) throws {
        var st = stat()
        if lstat(dir, &st) != 0 {
            guard errno == ENOENT else { throw SetupError(description: "cannot inspect \(dir): \(String(cString: strerror(errno)))") }
            guard mkdir(dir, 0o700) == 0 else { throw SetupError(description: "cannot create \(dir): \(String(cString: strerror(errno)))") }
            guard lstat(dir, &st) == 0 else { throw SetupError(description: "cannot inspect \(dir) after creating it") }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw SetupError(description: "\(dir) is not a plain directory (a symlink or a file); refusing to put the socket there")
        }
        guard st.st_uid == geteuid() else {
            throw SetupError(description: "\(dir) is owned by uid \(st.st_uid), not by this user; refusing")
        }
        guard (st.st_mode & 0o077) == 0 else {
            throw SetupError(description: String(format: "%@ has mode %o; it must be 0700 (chmod 700 it)", dir, st.st_mode & 0o777))
        }
    }

    /// Bind and listen. A stale socket left by an earlier run (a socket owned by
    /// us) is replaced; anything else at the path is an error, never deleted.
    func bind() throws {
        let dir = (path as NSString).deletingLastPathComponent
        try Self.prepareDirectory(dir)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < capacity else {
            throw SetupError(description: "socket path is \(path.utf8.count) bytes; the limit is \(capacity - 1)")
        }

        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == geteuid() else {
                throw SetupError(description: "\(path) exists and is not our old socket; refusing to replace it")
            }
            unlink(path)
        }

        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SetupError(description: "socket(): \(String(cString: strerror(errno)))") }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8) + [0])
        }
        // umask so the socket is never, even for an instant, reachable by others.
        let old = umask(0o077)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(old)
        guard bound == 0 else {
            let e = String(cString: strerror(errno)); close(fd); fd = -1
            throw SetupError(description: "bind \(path): \(e)")
        }
        guard chmod(path, 0o600) == 0, listen(fd, 64) == 0 else {
            let e = String(cString: strerror(errno)); close(fd); fd = -1
            throw SetupError(description: "listen \(path): \(e)")
        }
    }

    /// Accept forever on a thread of its own. Connections from an allowed peer go
    /// to `onAccept`; every other one is closed unread and logged.
    func start(onAccept: @escaping (Int32, Peer) -> Void) {
        let listenFD = fd
        let allowed = allowedUIDs
        let thread = Thread {
            while true {
                let client = accept(listenFD, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    Log.warn("http: accept on the socket failed: \(String(cString: strerror(errno)))")
                    exit(1)
                }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                guard let peer = Peer.of(client), allowed.contains(peer.uid) else {
                    let p = Peer.of(client)
                    Log.warn("http: refused a connection from uid \(p.map { String($0.uid) } ?? "?") "
                             + "(\(p?.program ?? "?")): only \(allowed.sorted()) may connect")
                    close(client)
                    continue
                }
                onAccept(client, peer)
            }
        }
        thread.name = "dev.homeport.bridge.accept"
        thread.start()
    }
}
