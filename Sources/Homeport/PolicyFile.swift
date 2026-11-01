import Foundation

/// Edits policy.json the way the shell scripts do: read, change one thing,
/// write the whole file back. Keys this code does not know stay as they are,
/// so a hand-edited file loses nothing. The bridge notices the write within
/// `Auth.policyRecheck`.
///
/// Shared by the `policy` subcommand and the settings page, so both change
/// the file in exactly one way and the parser (`Auth.parsePolicy`) is the
/// only reader.
struct PolicyFile {
    let url: URL
    private(set) var root: JSONObject

    init(url: URL = Auth.policyURL) throws {
        self.url = url
        if let data = try? Data(contentsOf: url) {
            guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject else {
                throw ToolError("\(url.path) is not valid JSON. Fix it by hand before using this.")
            }
            root = parsed
        } else {
            root = ["allowedUsers": [String](), "nodes": JSONObject()]
        }
    }

    /// The policy as the bridge would read it right now.
    var policy: Auth.Policy { Auth.parsePolicy(root) }

    // MARK: - Hidden Notes folders

    var hiddenFolders: [String] { Auth.parseHiddenNotes(root).folders }

    /// Writes the object form, which carries `local`; the old
    /// `readBlockedNoteFolders` key is folded in and removed.
    mutating func setHiddenFolders(_ folders: [String], local: Bool? = nil) {
        let current = Auth.parseHiddenNotes(root)
        var seen = Set<String>()
        root["hiddenNoteFolders"] = [
            "folders": folders.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted },
            "local": local ?? current.local
        ] as JSONObject
        root.removeValue(forKey: "readBlockedNoteFolders")
    }

    mutating func hideFolder(_ folder: String) { setHiddenFolders(hiddenFolders + [folder]) }
    mutating func unhideFolder(_ folder: String) throws {
        let current = hiddenFolders
        guard current.contains(folder) else { throw ToolError("\(folder) is not hidden.") }
        setHiddenFolders(current.filter { $0 != folder })
    }

    // MARK: - Messages

    var messagesRead: Auth.MessagesRead { Auth.parseMessagesRead(root.object("messagesRead")) }

    mutating func setMessages(mode: Auth.MessagesRead.Mode? = nil, handles: [String]? = nil, local: Bool? = nil) {
        let current = messagesRead
        root["messagesRead"] = [
            "mode": (mode ?? current.mode).rawValue,
            "fullReadHandles": (handles.map { $0.map(Auth.normalizeHandle) } ?? current.fullReadHandles.sorted()).sorted(),
            "local": local ?? current.local
        ] as JSONObject
    }

    mutating func allowHandle(_ handle: String) throws {
        let normalized = Auth.normalizeHandle(handle)
        guard PolicyFile.looksLikeHandle(normalized) else {
            throw ToolError("\(handle) does not look like a phone number or an email address.")
        }
        setMessages(handles: Array(messagesRead.fullReadHandles) + [normalized])
    }

    mutating func revokeHandle(_ handle: String) throws {
        let normalized = Auth.normalizeHandle(handle)
        guard messagesRead.fullReadHandles.contains(normalized) else { throw ToolError("\(handle) is not enrolled.") }
        setMessages(handles: messagesRead.fullReadHandles.filter { $0 != normalized })
    }

    static func looksLikeHandle(_ normalized: String) -> Bool {
        if normalized.contains("@") { return normalized.split(separator: "@").count == 2 }
        let digits = normalized.filter(\.isNumber)
        return digits.count >= 3 && digits.count <= 15 && normalized.allSatisfy { $0.isNumber || $0 == "+" }
    }

    // MARK: - File roots

    var filesRoots: [String] { (root["filesRoots"] as? [String] ?? []).filter { !$0.isEmpty } }

    mutating func setFilesRoots(_ roots: [String]) {
        var seen = Set<String>()
        root["filesRoots"] = roots.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    // MARK: - Local model

    var localModel: Auth.LocalModel { policy.localModel }

    mutating func setLocalModel(_ model: Auth.LocalModel) {
        if model.endpoint.isEmpty && model.headerName.isEmpty {
            root.removeValue(forKey: "localModel")
        } else {
            root["localModel"] = model.json
        }
    }

    // MARK: - Writing

    /// Atomic, owner-only: the file is policy, not secrets, but it decides what
    /// a model may read, so nobody else on the Mac should be able to edit it.
    func write() throws {
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try (data + Data("\n".utf8)).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
