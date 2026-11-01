import Foundation

/// `Homeport policy ...`: the same edits the settings page makes, from a
/// shell on the Mac. One validated command instead of three scripts; output
/// goes to stdout because this is a command, not the MCP stream.
enum PolicyCommand {
    static let usage = """
    usage: Homeport policy <command>

      show                                 the policy as the bridge reads it
      hide-folder <name-or-path>           hide a Notes folder from every model
      unhide-folder <name-or-path>
      messages mode heartbeat|full|off     how much of Messages a model may read (default heartbeat)
      messages allow <phone-or-email>      this one person in full
      messages revoke <phone-or-email>
      files-root add|remove <path>         where the files_* tools may look
      local notes|messages on|off          reserved: route these to the local model (no effect yet)
      local endpoint <url>|clear           an OpenAI-compatible base URL
      local header <name> <value>|clear    an optional header for a proxy
      local token                          read a bearer token from stdin into the keychain; empty removes it

    Edits land in ~/Library/Application Support/homeport/policy.json and apply within two seconds.
    """

    static func run(_ args: [String], policyURL: URL = Auth.policyURL, out: (String) -> Void = { print($0) },
                    readSecret: () -> String = { readLine(strippingNewline: true) ?? "" }) -> Int32 {
        do {
            var file = try PolicyFile(url: policyURL)
            switch args.first ?? "show" {
            case "show":
                out(describe(file))
                return 0
            case "hide-folder":
                file.hideFolder(try arg(args, 1, "folder name or path"))
            case "unhide-folder":
                try file.unhideFolder(try arg(args, 1, "folder name or path"))
            case "messages":
                switch args.dropFirst().first ?? "" {
                case "mode":
                    guard let mode = Auth.MessagesRead.Mode(rawValue: try arg(args, 2, "heartbeat, full or off").lowercased()) else {
                        throw ToolError("mode must be heartbeat, full or off.")
                    }
                    file.setMessages(mode: mode)
                case "allow": try file.allowHandle(try arg(args, 2, "phone or email"))
                case "revoke": try file.revokeHandle(try arg(args, 2, "phone or email"))
                default: throw ToolError("messages takes mode, allow or revoke.")
                }
            case "files-root":
                let path = try arg(args, 2, "a directory")
                switch args.dropFirst().first ?? "" {
                case "add": file.setFilesRoots(file.filesRoots + [path])
                case "remove": file.setFilesRoots(file.filesRoots.filter { $0 != path })
                default: throw ToolError("files-root takes add or remove.")
                }
            case "local":
                try local(&file, Array(args.dropFirst()), readSecret: readSecret, out: out)
            case "help", "-h", "--help":
                out(usage)
                return 0
            default:
                throw ToolError("Unknown command \(args[0]).\n\n" + usage)
            }
            try file.write()
            out(describe(file))
            return 0
        } catch let error as ToolError {
            FileHandle.standardError.write(Data(("homeport policy: " + error.message + "\n").utf8))
            return 1
        } catch {
            FileHandle.standardError.write(Data(("homeport policy: \(error)\n").utf8))
            return 1
        }
    }

    private static func local(_ file: inout PolicyFile, _ args: [String],
                              readSecret: () -> String, out: (String) -> Void) throws {
        var model = file.localModel
        switch args.first ?? "" {
        case "notes", "messages":
            let on: Bool
            switch args.dropFirst().first ?? "" {
            case "on": on = true
            case "off": on = false
            default: throw ToolError("local \(args[0]) takes on or off.")
            }
            if args[0] == "notes" { file.setHiddenFolders(file.hiddenFolders, local: on) }
            else { file.setMessages(local: on) }
            return
        case "endpoint":
            let value = try arg(args, 1, "a URL or clear")
            if value == "clear" { model.endpoint = "" }
            else {
                guard let url = URL(string: value), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil else {
                    throw ToolError("endpoint must be an http(s) URL.")
                }
                model.endpoint = value
            }
        case "header":
            let name = try arg(args, 1, "a header name or clear")
            if name == "clear" { model.headerName = ""; model.headerValue = "" }
            else { model.headerName = name; model.headerValue = try arg(args, 2, "the header value") }
        case "token":
            out("Paste the token and press return (empty removes it):")
            let token = readSecret().trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty { try Keychain.deleteToken(); out("Token removed from the keychain.") }
            else { try Keychain.setToken(token); out("Token stored in the keychain.") }
            return
        default:
            throw ToolError("local takes notes, messages, endpoint, header or token.")
        }
        file.setLocalModel(model)
    }

    private static func arg(_ args: [String], _ index: Int, _ what: String) throws -> String {
        guard args.count > index, !args[index].isEmpty else { throw ToolError("Missing \(what).\n\n" + usage) }
        return args[index]
    }

    /// Plain text, one fact per line; the same facts bridge_ping reports.
    static func describe(_ file: PolicyFile) -> String {
        let p = file.policy
        var lines: [String] = []
        lines.append("policy: \(file.url.path)")
        lines.append("devices: " + (p.byAddress.isEmpty ? "none enrolled" :
            p.byAddress.map { "\($0.value.node) (\($0.value.scopes.map(\.rawValue).sorted().joined(separator: ",")))" }.sorted().joined(separator: ", ")))
        lines.append("hidden notes folders: " + (p.hiddenNotes.folders.isEmpty ? "none" : p.hiddenNotes.folders.joined(separator: ", "))
            + (p.hiddenNotes.local ? "  [local: on, reserved]" : ""))
        lines.append("messages: \(p.messagesRead.mode.rawValue)"
            + (p.messagesRead.fullReadHandles.isEmpty ? "" : "; full read for " + p.messagesRead.fullReadHandles.sorted().joined(separator: ", "))
            + (p.messagesRead.local ? "  [local: on, reserved]" : ""))
        lines.append("files roots: " + (p.filesRoots.isEmpty ? "none (file tools off)" : p.filesRoots.joined(separator: ", ")))
        lines.append("local model: " + (p.localModel.isConfigured ? p.localModel.endpoint : "not configured")
            + (p.localModel.headerName.isEmpty ? "" : "; header \(p.localModel.headerName)")
            + (Keychain.hasToken() ? "; token in keychain" : "; no token"))
        return lines.joined(separator: "\n")
    }
}
