import Foundation

/// Newline-delimited JSON-RPC over stdin/stdout — the transport every local MCP
/// client (Claude Desktop, Claude Code) uses when it spawns this binary.
///
/// Replies may complete out of order; each JSON line is written atomically.
///
/// stdin is read on a background thread and the main thread runs the main
/// dispatch queue, as the HTTP transport does. MapKit and CoreLocation deliver
/// their completion handlers on the main queue, so a main thread parked in
/// `readLine` would make every `maps_*` call wait out its deadline.
enum StdioTransport {

    static func run(server: MCPServer) -> Never {
        let out = FileHandle.standardOutput
        let outputLock = NSLock()
        let pending = DispatchGroup()
        let send: Responder = { msg in
            var data = JSON.line(msg)
            data.append(0x0A) // newline delimiter
            outputLock.lock(); defer { outputLock.unlock() }
            out.write(data)
        }

        let reader = Thread {
            while let line = readLine(strippingNewline: true) {
                pending.enter()
                server.handleRawLine(line, respondWith: send, completed: { pending.leave() })
            }
            // Drain replies (including deadline errors), never wait for stuck handlers.
            pending.wait()
            Log.info("stdin closed; exiting")
            exit(0)
        }
        reader.name = "dev.homeport.stdin"
        reader.start()
        dispatchMain()
    }
}
