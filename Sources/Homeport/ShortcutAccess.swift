import CoreFoundation
import CryptoKit
import Darwin
import Foundation

/// Caller credentials stay outside tool arguments, audit records and job results.
enum ShortcutAccess {
    struct Context {
        let node: String?
        let digest: [UInt8]?

        init(node: String?, authorization: String? = nil) {
            self.node = node
            let parts = authorization?.split(separator: " ", omittingEmptySubsequences: false) ?? []
            if parts.count == 2, parts[0].lowercased() == "bearer", !parts[1].isEmpty,
               parts[1].utf8.allSatisfy({ $0 > 32 && $0 < 127 }) {
                digest = Array(SHA256.hash(data: Data(parts[1].utf8)))
            } else {
                digest = nil
            }
        }

        static func localOrNode(_ node: String?) -> Context {
            let token = node == nil ? ProcessInfo.processInfo.environment["HOMEPORT_CALLER_TOKEN"] : nil
            return Context(node: node, authorization: token.map { "Bearer \($0)" })
        }

        // Separate same-node callers' caches and jobs without retaining the bearer token.
        var partition: String {
            digest.map { ":credential:" + $0.map { String(format: "%02x", $0) }.joined() } ?? ""
        }
    }

    private static let contextKey = "dev.homeport.shortcut-caller"
    private final class Box {
        let value: Context
        init(_ value: Context) { self.value = value }
    }
    static var current: Context? { (Thread.current.threadDictionary[contextKey] as? Box)?.value }

    static func with<T>(_ context: Context, _ work: () throws -> T) rethrows -> T {
        let previous = Thread.current.threadDictionary[contextKey]
        Thread.current.threadDictionary[contextKey] = Box(context)
        defer { Thread.current.threadDictionary[contextKey] = previous }
        return try work()
    }

    static var fileURL: URL {
        if let path = ProcessInfo.processInfo.environment["HOMEPORT_SHORTCUTS_FILE"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return Auth.policyURL.deletingLastPathComponent().appendingPathComponent("shortcuts.json")
    }

    struct Caller {
        let node: String
        let digest: [UInt8]
    }
    struct Config {
        let callers: [String: Caller]
        let shortcuts: [String: Set<String>]
    }

    private static var invalid: ToolError {
        ToolError("Shortcut access refused: shortcuts.json is unreadable or invalid; nothing ran. Ask the owner to repair it.")
    }

    /// Only ENOENT enables migration fallback. Unreadable files and broken symlinks fail closed.
    static func load(_ url: URL) throws -> Config? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw invalid
        }
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject else { throw invalid }
        return try parse(root)
    }

    static func parse(_ root: JSONObject) throws -> Config {
        guard Set(root.keys) == ["version", "callers", "shortcuts"],
              let version = root["version"] as? NSNumber,
              CFGetTypeID(version) == CFNumberGetTypeID(), version == 1,
              let entries = root["callers"] as? JSONObject,
              let rows = root["shortcuts"] as? [JSONObject] else { throw invalid }
        var callers: [String: Caller] = [:]
        for (id, raw) in entries {
            guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let row = raw as? JSONObject, Set(row.keys) == ["node", "tokenSha256"],
                  let node = row.string("node"), !node.isEmpty, node == node.trimmingCharacters(in: .whitespacesAndNewlines),
                  let hash = row.string("tokenSha256"), hash.utf8.count == 64,
                  hash.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
            else { throw invalid }
            let bytes = Array(hash.utf8)
            let digest = stride(from: 0, to: 64, by: 2).map {
                UInt8(String(bytes: bytes[$0..<$0 + 2], encoding: .utf8)!, radix: 16)!
            }
            callers[id] = Caller(node: node, digest: digest)
        }
        var shortcuts: [String: Set<String>] = [:]
        for row in rows {
            guard Set(row.keys) == ["name", "callers"],
                  let name = row.string("name"), !name.isEmpty, name == Auth.normalizeShortcut(name),
                  shortcuts[name] == nil, let ids = row["callers"] as? [String],
                  ids.allSatisfy({ callers[$0] != nil }) else { throw invalid }
            shortcuts[name] = Set(ids)
        }
        return Config(callers: callers, shortcuts: shortcuts)
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == 32, b.count == 32 else { return false }
        var difference: UInt8 = 0
        for i in 0..<32 { difference |= a[i] ^ b[i] }
        return difference == 0
    }

    // Injectable snapshots keep security tests away from the live owner configuration.
    static var policy: () -> Auth.Policy = { Auth.policy() }
    static var config: () throws -> Config? = { try load(fileURL) }

    static func runnableNames() throws -> Set<String> {
        let context = current ?? .localOrNode(nil)
        guard context.node == nil || policy().byAddress.values.contains(where: {
            $0.node == context.node && $0.scopes.contains(.run)
        }) else { throw ToolError("Shortcut access refused: this node needs the run scope; nothing ran.") }
        guard let config = try config() else {
            guard context.node != nil else {
                throw ToolError("Shortcut access refused: stdio needs shortcuts.json and a caller token; nothing ran.")
            }
            return ShortcutsTools.allowedShortcuts()
        }
        guard let digest = context.digest else {
            throw ToolError("Shortcut access refused: supply Authorization: Bearer <token>; nothing ran.")
        }
        let ids = Set(config.callers.compactMap { id, caller in
            constantTimeEqual(digest, caller.digest) && caller.node == (context.node ?? "stdio") ? id : nil
        })
        return Set(config.shortcuts.compactMap { name, callers in callers.isDisjoint(with: ids) ? nil : name })
    }

    static func authorize(_ name: String) throws {
        guard try runnableNames().contains(Auth.normalizeShortcut(name)) else {
            throw ToolError("Shortcut access refused for this caller, node or exact name; nothing ran. Ask the owner to check shortcuts.json.")
        }
    }

    static func discovery() -> [JSONObject] {
        ((try? runnableNames()) ?? []).sorted().map { ["name": $0, "runnable": true] }
    }
}
