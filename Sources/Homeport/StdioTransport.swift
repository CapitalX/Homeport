import Foundation

/// Newline-delimited JSON-RPC over stdin/stdout — the transport every local MCP
/// client (Claude Desktop, Claude Code) uses when it spawns this binary.
///
/// Replies may complete out of order; each JSON line is written atomically.
enum StdioTransport {

    static func run(server: MCPServer) {
        let out = FileHandle.standardOutput
        let outputLock = NSLock()
        let pending = DispatchGroup()
        let send: Responder = { msg in
            var data = JSON.line(msg)
            data.append(0x0A) // newline delimiter
            outputLock.lock(); defer { outputLock.unlock() }
            out.write(data)
        }

        while let line = readLine(strippingNewline: true) {
            pending.enter()
            server.handleRawLine(line, respondWith: send, completed: { pending.leave() })
        }
        // Drain replies (including deadline errors), never wait for stuck handlers.
        pending.wait()
        Log.info("stdin closed; exiting")
    }
}
