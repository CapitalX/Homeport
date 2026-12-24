import CoreServices
import Foundation
import PDFKit

/// Which directories the file tools may touch: `filesRoots` in policy.json.
///
/// Full Disk Access makes the whole home directory readable to this process,
/// so the boundary has to be policy. Empty means none, and the tools say so
/// instead of guessing a default like ~/Documents: a model reading a folder
/// the owner never named is the failure this exists to prevent. Every path a
/// tool receives is resolved (tilde, `..`, symlinks) and must land inside a
/// root; Spotlight results are checked the same way on the way out.
enum FilesPolicy {
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// The configured roots, resolved. Roots that do not exist are kept out so
    /// a typo cannot be "inside" by accident.
    static func roots(from configured: [String] = Auth.policy().filesRoots, home: URL = home) -> [URL] {
        configured.compactMap { raw -> URL? in
            let url = expand(raw, home: home).resolvingSymlinksInPath().standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            return url
        }
    }

    static func expand(_ raw: String, home: URL) -> URL {
        if raw == "~" { return home }
        if raw.hasPrefix("~/") { return home.appendingPathComponent(String(raw.dropFirst(2))) }
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw) }
        return home.appendingPathComponent(raw)
    }

    static func isInside(_ url: URL, root: URL) -> Bool {
        let a = url.standardizedFileURL.pathComponents, r = root.standardizedFileURL.pathComponents
        return a.count >= r.count && Array(a.prefix(r.count)) == r
    }

    /// Whether `url` is `folder` or inside it, however the path spells it: `~/library` names
    /// the same folder, so a rule that REFUSES compares folders on disk, not their names.
    static func isUnder(_ url: URL, folder: URL) -> Bool {
        func identity(_ url: URL) -> [NSNumber]? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let volume = attrs[.systemNumber] as? NSNumber, let file = attrs[.systemFileNumber] as? NSNumber else { return nil }
            return [volume, file]
        }
        guard let wanted = identity(folder) else { return false }
        var at = url
        while at.pathComponents.count > 1 {
            if identity(at) == wanted { return true }
            at.deleteLastPathComponent()
        }
        return false
    }

    /// The app `url` belongs to, when the owner's policy withholds what that app holds; nil when
    /// it may be opened. Files people texted sit in ~/Library/Messages and files attached to notes
    /// in the Notes containers, so a root wide enough to include those folders is no way around
    /// `messagesRead` or `hiddenNoteFolders`. Their names count too. Which person or which note a
    /// file came from is not known here, so one enrolled handle opens nothing and one hidden
    /// folder closes all of Notes' files.
    static func withheldApp(_ url: URL, policy: Auth.Policy, home: URL) -> String? {
        func among(_ folders: String...) -> Bool {
            folders.contains { isUnder(url, folder: home.appendingPathComponent("Library/" + $0)) }
        }
        if policy.messagesRead.mode != .full, among("Messages") { return "Messages" }
        if !policy.hiddenNotes.folders.isEmpty,
           among("Group Containers/group.com.apple.notes", "Containers/com.apple.Notes") { return "Notes" }
        return nil
    }

    /// Whether a Spotlight hit may be shown: really inside a root, and not withheld by policy.
    static func mayShow(_ url: URL, roots: [URL], policy: Auth.Policy = Auth.policy(), home: URL = home) -> Bool {
        let real = url.resolvingSymlinksInPath()
        return roots.contains { isInside(real, root: $0) } && withheldApp(real, policy: policy, home: home) == nil
    }

    /// The real location of `path`, provided it is inside a root. For a path
    /// that does not exist yet (an export destination) the nearest existing
    /// ancestor is what gets resolved, so a symlink out of a root cannot be
    /// used as a drop point either.
    static func resolve(_ path: String, roots: [URL]? = nil, home: URL = home, mustExist: Bool = true,
                        policy: Auth.Policy = Auth.policy()) throws -> URL {
        let roots = roots ?? self.roots()
        guard !roots.isEmpty else {
            throw ToolError("No file roots are configured, so the file tools are off.",
                            hint: "Add \"filesRoots\": [\"~/Documents\"] (any directories) to "
                                + "~/Library/Application Support/homeport/policy.json on the Mac. No restart is needed.")
        }
        let requested = expand(path, home: home).standardizedFileURL
        let fm = FileManager.default
        var resolved = requested.resolvingSymlinksInPath().standardizedFileURL
        if !fm.fileExists(atPath: requested.path) {
            guard !mustExist else { throw ToolError("No file or folder at \(path).") }
            // Resolve the deepest existing ancestor and re-append the rest.
            var ancestor = requested
            var tail: [String] = []
            while !fm.fileExists(atPath: ancestor.path), ancestor.pathComponents.count > 1 {
                tail.insert(ancestor.lastPathComponent, at: 0)
                ancestor.deleteLastPathComponent()
            }
            resolved = tail.reduce(ancestor.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.standardizedFileURL
        }
        guard roots.contains(where: { isInside(resolved, root: $0) }) else {
            throw ToolError("\(path) is outside the configured file roots, so it is not readable here.",
                            hint: "Roots: " + roots.map(\.path).joined(separator: ", ")
                                + ". Add a directory to filesRoots in policy.json to allow it.")
        }
        if let app = withheldApp(resolved, policy: policy, home: home) {
            throw ToolError("\(path) belongs to \(app), and the owner's policy withholds files kept there.",
                            hint: app == "Notes" ? "The notes tools cover the notes that may be seen."
                                                 : "On the Mac, ./pipeline/messages-access.sh mode full opens it.")
        }
        return resolved
    }
}

/// Files on this Mac, inside the configured roots: list, search (Spotlight),
/// recent, and read the text of plain-text files and PDFs or look at a picture. Read-only.
enum FilesTools {
    static let all: [Tool] = [listTool, searchTool, recentTool, readTool]

    private static let stamp = ISO8601DateFormatter()

    /// What a user may ask Spotlight for by kind, as content type trees.
    static let kinds: [String: String] = [
        "folder": "public.folder", "image": "public.image", "pdf": "com.adobe.pdf",
        "text": "public.text", "audio": "public.audio", "video": "public.movie",
        "spreadsheet": "public.spreadsheet", "presentation": "public.presentation",
        "document": "public.composite-content"
    ]

    static func entry(_ url: URL) -> JSONObject {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
                                                       .isSymbolicLinkKey, .typeIdentifierKey])
        var o: JSONObject = ["id": url.path, "path": url.path, "name": url.lastPathComponent,
                             "isDirectory": values?.isDirectory ?? false]
        if let size = values?.fileSize { o["bytes"] = size }
        if let modified = values?.contentModificationDate { o["modified"] = stamp.string(from: modified) }
        if values?.isSymbolicLink == true { o["isSymlink"] = true }
        if let type = values?.typeIdentifier { o["type"] = type }
        return o
    }

    // MARK: files_list

    private static let listTool = Tool(
        name: "files_list",
        description: """
        List a folder inside the Mac's configured file roots (`filesRoots` in policy.json; the error \
        names them when a path is outside). Entries carry name, path, isDirectory, bytes, modified \
        and the content type. Hidden files are skipped unless `includeHidden`. Folders only, never \
        the contents of files: use files_read for that.
        """,
        inputSchema: Schema.object([
            "path": Schema.string("Folder to list, absolute or ~-relative; a configured root when omitted"),
            "includeHidden": Schema.boolean("Include dot-files (default false)"),
            "limit": Schema.integer("Max entries (default 200)")
        ]),
        handler: { args in
            let roots = FilesPolicy.roots()
            let url: URL
            if let path = args.string("path"), !path.isEmpty {
                url = try FilesPolicy.resolve(path, roots: roots)
            } else if roots.count == 1, let only = roots.first {
                url = only
            } else {
                _ = try FilesPolicy.resolve("~", roots: roots) // throws the "no roots" error when empty
                return ["roots": roots.map(\.path), "count": roots.count,
                        "message": "Several roots are configured; pass one as `path`."]
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                throw ToolError("\(url.path) is a file, not a folder.", hint: "files_read opens it.")
            }
            let options: FileManager.DirectoryEnumerationOptions = args.bool("includeHidden") == true ? [] : [.skipsHiddenFiles]
            let children = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                options: options).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            let limit = max(1, args.int("limit") ?? 200)
            let shown = children.prefix(limit)
            var out: JSONObject = ["path": url.path, "count": shown.count, "total": children.count,
                                   "entries": shown.map(entry)]
            if children.count > shown.count {
                out["truncated"] = true
                out["message"] = "Showing \(shown.count) of \(children.count) entries. Raise `limit`."
            }
            return out
        }
    )

    // MARK: files_search

    /// A Spotlight query over the roots (or one folder inside them).
    static func spotlight(query: String, scopes: [URL], limit: Int) throws -> [URL] {
        guard let q = MDQueryCreate(kCFAllocatorDefault, query as CFString, nil, nil) else {
            throw ToolError("Spotlight refused the query.")
        }
        MDQuerySetSearchScope(q, scopes.map(\.path) as CFArray, 0)
        MDQuerySetMaxCount(q, limit)
        guard MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else {
            throw ToolError("Spotlight could not run the query. Is indexing enabled for these folders?")
        }
        var out: [URL] = []
        for i in 0..<MDQueryGetResultCount(q) {
            guard let raw = MDQueryGetResultAtIndex(q, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            if let path = MDItemCopyAttribute(item, kMDItemPath) as? String {
                out.append(URL(fileURLWithPath: path))
            }
        }
        return out
    }

    /// Quote a value for an MDQuery string literal.
    static func mdQuote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func searchQuery(text: String, kind: String?, modifiedAfterDays: Int?) -> String {
        var parts = ["(kMDItemFSName == \(mdQuote("*" + text + "*"))cd || kMDItemTextContent == \(mdQuote(text))cdw)"]
        if let kind, let type = kinds[kind] { parts.append("kMDItemContentTypeTree == \(mdQuote(type))") }
        if let days = modifiedAfterDays { parts.append("kMDItemContentModificationDate >= $time.now(-\(days * 86_400))") }
        return parts.joined(separator: " && ")
    }

    private static let searchTool = Tool(
        name: "files_search",
        description: """
        Find files by name or content with Spotlight, inside the configured roots (or one folder \
        under them). `query` matches file names (substring) and indexed text (whole words). Narrow \
        with `kind` (\(kinds.keys.sorted().joined(separator: ", "))) and `modifiedWithinDays`. \
        Returns path, bytes, modified and type per hit; read one with files_read.
        """,
        inputSchema: Schema.object([
            "query": Schema.string("Words to find in file names or contents"),
            "path": Schema.string("Only under this folder (must be inside a root); every root when omitted"),
            "kind": Schema.string("Only this kind of file", enumValues: kinds.keys.sorted()),
            "modifiedWithinDays": Schema.integer("Only files changed in the last N days"),
            "limit": Schema.integer("Max hits (default 50, max 500)")
        ], required: ["query"]),
        handler: { args in
            let text = try requireString(args, "query", "words to search for")
            let roots = FilesPolicy.roots()
            let scopes = try args.string("path").flatMap { $0.isEmpty ? nil : $0 }
                .map { [try FilesPolicy.resolve($0, roots: roots)] } ?? roots
            guard !scopes.isEmpty else { _ = try FilesPolicy.resolve("~", roots: roots); return [:] as JSONObject }
            let limit = min(max(1, args.int("limit") ?? 50), 500)
            let hits = try spotlight(query: searchQuery(text: text, kind: args.string("kind"),
                                                       modifiedAfterDays: args.int("modifiedWithinDays")),
                                     scopes: scopes, limit: limit)
                // Spotlight follows its own view of the tree; the roots are the boundary.
                .filter { FilesPolicy.mayShow($0, roots: roots) }
            var out: JSONObject = ["count": hits.count, "files": hits.map(entry)]
            if hits.count >= limit {
                out["truncated"] = true
                out["message"] = "Stopped at \(limit) hits; narrow the query or raise `limit`."
            }
            if hits.isEmpty { out["message"] = "No files matched \(text) under the configured roots." }
            return out
        }
    )

    // MARK: files_recent

    private static let recentTool = Tool(
        name: "files_recent",
        description: """
        Files changed recently inside the configured roots, newest first: what was worked on. \
        `days` defaults to 7. Narrow with `path` (a folder inside a root) or `kind`.
        """,
        inputSchema: Schema.object([
            "days": Schema.integer("Look back this many days (default 7)"),
            "path": Schema.string("Only under this folder (must be inside a root)"),
            "kind": Schema.string("Only this kind of file", enumValues: kinds.keys.sorted()),
            "limit": Schema.integer("Max files (default 50, max 500)")
        ]),
        handler: { args in
            let roots = FilesPolicy.roots()
            let scopes = try args.string("path").flatMap { $0.isEmpty ? nil : $0 }
                .map { [try FilesPolicy.resolve($0, roots: roots)] } ?? roots
            guard !scopes.isEmpty else { _ = try FilesPolicy.resolve("~", roots: roots); return [:] as JSONObject }
            let days = max(1, args.int("days") ?? 7)
            let limit = min(max(1, args.int("limit") ?? 50), 500)
            var parts = ["kMDItemContentModificationDate >= $time.now(-\(days * 86_400))",
                         "kMDItemContentTypeTree != \"public.folder\""]
            if let kind = args.string("kind"), let type = kinds[kind] { parts.append("kMDItemContentTypeTree == \(mdQuote(type))") }
            let hits = try spotlight(query: parts.joined(separator: " && "), scopes: scopes, limit: limit * 4)
                .filter { FilesPolicy.mayShow($0, roots: roots) }
                .map(entry)
                .sorted { ($0.string("modified") ?? "") > ($1.string("modified") ?? "") }
                .prefix(limit)
            return ["count": hits.count, "days": days, "files": Array(hits)] as JSONObject
        }
    )

    // MARK: files_read

    static let maxReadBytes = 25 * 1024 * 1024

    /// Text out of a file: UTF-8 (or Latin-1) for plain text, PDFKit for PDFs.
    static func text(of url: URL) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attrs[.size] as? Int, size > maxReadBytes {
            throw ToolError("\(url.lastPathComponent) is \(size / (1024 * 1024)) MB; files over \(maxReadBytes / (1024 * 1024)) MB are not read.")
        }
        if url.pathExtension.lowercased() == "pdf" {
            guard let document = PDFDocument(url: url) else { throw ToolError("Could not open the PDF.") }
            guard let text = document.string, !text.isEmpty else {
                throw ToolError("The PDF has no extractable text (a scan without OCR).")
            }
            return text
        }
        let data = try Data(contentsOf: url)
        // A NUL byte in the first chunk means binary; say so instead of returning noise.
        guard !data.prefix(8192).contains(0) else {
            throw ToolError("\(url.lastPathComponent) is not a text file or a picture.",
                            hint: "files_read handles plain text, PDFs and pictures. files_list shows the type.")
        }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    /// Messages and Notes keep their pictures, and macOS keeps copies of them, under ~/Library. A root
    /// wide enough to reach in there must not be a way around `messagesRead` or `hiddenNoteFolders`,
    /// so while either withholds something only the cloud folders in ~/Library are open to pictures.
    static func isWithheldPicture(_ url: URL, policy: Auth.Policy, home: URL) -> Bool {
        guard !ScreenTools.hiddenApps(messages: policy.messagesRead, notes: policy.hiddenNotes).isEmpty else { return false }
        let library = home.appendingPathComponent("Library")
        return FilesPolicy.isUnder(url, folder: library)
            && !["Mobile Documents", "CloudStorage"].contains { FilesPolicy.isUnder(url, folder: library.appendingPathComponent($0)) }
    }

    /// The picture at `url`, or nil when it is something else. Text stays text whatever its name
    /// (an SVG), and a PDF keeps going to PDFKit.
    private static func openPicture(_ url: URL, policy: Auth.Policy, home: URL) throws -> ImageResult? {
        guard url.pathExtension.lowercased() != "pdf" else { return nil }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        // Over the size limit is nil too: `text(of:)` says so for every kind of file.
        guard let start = try file.read(upToCount: 8192), start.contains(0), try file.seekToEnd() <= UInt64(maxReadBytes),
              let picture = try Pictures.result(of: url, json: ["path": url.path, "name": url.lastPathComponent]) else { return nil }
        guard !isWithheldPicture(url, policy: policy, home: home) else {
            throw ToolError("Pictures under ~/Library are not returned while the owner's policy withholds Messages or Notes, "
                            + "because those apps keep theirs there.")
        }
        return picture
    }

    /// `files_read`, with the policy and home folder it runs under.
    static func read(_ args: JSONObject, policy: Auth.Policy = Auth.policy(), home: URL = FilesPolicy.home) throws -> Any {
        let path = try requireString(args, "path", "file path")
        let url = try FilesPolicy.resolve(path, roots: FilesPolicy.roots(from: policy.filesRoots, home: home), home: home,
                                          policy: policy)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw ToolError("\(path) is a folder.", hint: "files_list lists it.")
        }
        if let picture = try openPicture(url, policy: policy, home: home) { return picture }
        let whole = try text(of: url)
        let max = Swift.max(1, args.int("maxCharacters") ?? 20_000)
        let offset = Swift.max(0, args.int("offset") ?? 0)
        let slice = String(whole.dropFirst(offset).prefix(max))
        var out: JSONObject = ["path": url.path, "name": url.lastPathComponent,
                               "totalCharacters": whole.count, "offset": offset, "text": slice]
        if offset + slice.count < whole.count {
            out["truncated"] = true
            out["nextOffset"] = offset + slice.count
            out["message"] = "Showing characters \(offset)-\(offset + slice.count) of \(whole.count). "
                + "Re-call with offset: \(offset + slice.count) for the next part."
        }
        return out
    }

    private static let readTool = Tool(
        name: "files_read",
        description: """
        Read one file inside the configured roots. Plain text of any kind (code, Markdown, CSV, \
        JSON) and the text layer of a PDF come back as `text` with `totalCharacters`, and \
        `truncated` when `maxCharacters` (default 20000) cut it; page through with `offset`. A \
        picture (JPEG, PNG, HEIC, GIF, TIFF, WebP) comes back as an image you can look at, scaled \
        down to at most \(ScreenTools.maxSide) pixels, with its `width` and `height`; call it directly for that, \
        because a batch or job returns only text. Other binary files are refused rather than dumped.
        """,
        inputSchema: Schema.object([
            "path": Schema.string("The file, absolute or ~-relative"),
            "maxCharacters": Schema.integer("Text only: return at most this many characters (default 20000)"),
            "offset": Schema.integer("Text only: start this many characters in (default 0)")
        ], required: ["path"]),
        handler: { try FilesTools.read($0) }
    )
}
