import CryptoKit
import Foundation

enum AppleDocsTools {
    private struct IndexInProgress: Error { let framework: String }
    private static let crawlLock = NSLock()
    private static var activeFramework: String?

    static let all = tools()

    static func tools(cache: URL = AppleDocsStore.path,
                      navigator: @escaping (String) throws -> Data? = AppleDocsNetwork.navigator,
                      page: @escaping (String) throws -> Data? = AppleDocsNetwork.crawlPage) -> [Tool] {
        [
            Tool(name: "appledocs_search",
                 description: "Search cached Apple Developer documentation. Exact symbols rank first, followed by relevant sections.",
                 inputSchema: Schema.object([
                    "query": Schema.string("Symbol such as Array or natural-language keywords"),
                    "framework": Schema.string("Optional framework ID, such as swift or foundation"),
                    "kind": Schema.string("Optional symbol kind or role, such as struct, property or article"),
                    "limit": Schema.integer("Maximum results, default 8 and capped at 25")
                 ], required: ["query"]),
                 handler: { try search($0, store: AppleDocsStore(path: cache)) }),
            Tool(name: "appledocs_get",
                 description: "Read an Apple Developer documentation page as Markdown and cache it for search.",
                 inputSchema: Schema.object([
                    "ref": Schema.string("Apple or Sosumi URL, doc:// identifier, documentation path, or an indexed symbol"),
                    "live": Schema.boolean("Fetch a fresh copy from Apple even if already cached")
                 ], required: ["ref"]),
                 handler: { try get($0, store: AppleDocsStore(path: cache)) }),
            Tool(name: "appledocs_frameworks",
                 description: "List indexed frameworks or index and refresh one Apple framework. A large crawl can run as a bridge_job.",
                 inputSchema: Schema.object([
                    "action": Schema.string("List cached frameworks (default) or index one framework", enumValues: ["list", "index"]),
                    "framework": Schema.string("Apple framework ID for index, such as foundation")
                 ]),
                 handler: { args in
                    switch args.string("action") ?? "list" {
                    case "list": return try AppleDocsStore(path: cache).frameworkList()
                    case "index":
                        do {
                            return try index(args.string("framework") ?? "", store: AppleDocsStore(path: cache),
                                             navigator: navigator, page: page)
                        } catch let active as IndexInProgress {
                            throw ToolError("Already indexing \(active.framework).")
                        }
                    default: throw ToolError("Action must be list or index.")
                    }
                 })
        ]
    }

    static func search(_ args: JSONObject, store: AppleDocsStore) throws -> JSONObject {
        let query = try requireString(args, "query", "a symbol or keywords").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw ToolError("Provide a symbol or keywords to search.") }
        let results = try store.search(query, framework: args.string("framework"), kind: args.string("kind"),
                                       limit: min(max(args.int("limit") ?? 8, 1), 25))
        var result: JSONObject = ["query": query, "results": results]
        if results.isEmpty, try !store.hasPages() {
            result["Hint"] = "Run appledocs_frameworks with action: index, or fetch a page with appledocs_get."
        }
        return result
    }

    static func get(_ args: JSONObject, store: AppleDocsStore, fetch: (String) throws -> Data? = AppleDocsNetwork.page) throws -> JSONObject {
        let ref = try requireString(args, "ref", "an Apple documentation URL, path or symbol")
        let hint = "Use appledocs_search to find the page by symbol or keywords."
        guard let path = AppleDocC.normalize(ref) else { throw ToolError("Invalid Apple documentation reference.", hint: hint) }
        let cached = try store.lookup(path: path, symbol: ref.trimmingCharacters(in: .whitespacesAndNewlines))
        if let cached, args.bool("live") != true { return cached.result(cached: true) }
        let resolved = cached?.path ?? path
        guard AppleDocC.isDocPath(resolved) else { throw ToolError("Invalid Apple documentation path.", hint: hint) }
        guard let raw = try fetch(resolved) else { throw ToolError("Apple documentation page not found.", hint: hint) }
        let doc = try AppleDocC.render(json(raw), path: resolved)
        try store.save(doc, sha: hash(raw), source: "live")
        return doc.result(cached: false)
    }

    static func index(_ name: String, store: @autoclosure () throws -> AppleDocsStore,
                      navigator: (String) throws -> Data? = AppleDocsNetwork.navigator,
                      page: (String) throws -> Data? = AppleDocsNetwork.crawlPage) throws -> JSONObject {
        guard let framework = AppleDocC.frameworkID(name) else {
            throw ToolError("Provide a valid Apple framework ID to index.",
                            hint: "Use a framework ID such as foundation (2–64 letters, digits, dots, underscores or hyphens).")
        }
        let active = crawlLock.withLock {
            let active = activeFramework
            if active == nil { activeFramework = framework }
            return active
        }
        if let active { throw IndexInProgress(framework: active) }
        defer { crawlLock.withLock { activeFramework = nil } }

        let store = try store()
        let stopAt = DispatchTime.now() + (Watchdog.ceiling - AppleDocsNetwork.crawlPageBudget - 15)
        let call = CallDeadline.current
        func check() throws {
            if call?.isCancelled == true || call?.isBackground == true { try call?.checkRemaining() }
            // Direct reads can finish after their caller has received a job ID.
            guard DispatchTime.now() < stopAt else {
                throw ToolError("Apple documentation indexing reached the bridge time limit.")
            }
        }
        let paths: [String]
        do {
            guard let raw = try navigator(framework) else { throw ToolError("Apple has no navigator index for this framework.") }
            paths = try AppleDocC.navigatorPaths(json(raw), framework: framework)
        } catch {
            let message = (error as? ToolError)?.message ?? "Could not load the Apple navigator index."
            try store.recordIndexError(framework, message)
            throw ToolError(message, hint: "Check the framework ID or use appledocs_get to fetch a single page.")
        }

        let existing = try store.hashes(framework: framework)
        var stale = existing
        var updated = 0, missing = 0, failed = 0
        // Fetch in groups of four while the crawl worker owns the database connection.
        for offset in stride(from: 0, to: paths.count, by: 4) {
            try check()
            let batch = Array(paths.dropFirst(offset).prefix(4))
            let results = batch.map { _ in MapsTools.ResultBox<Data?>() }
            DispatchQueue.concurrentPerform(iterations: batch.count) { index in
                results[index].set(Result { try page(batch[index]) })
            }
            for (path, result) in zip(batch, results) {
                let sha: String
                let rendered: AppleDoc?
                do {
                    guard let raw = try result.get() else { missing += 1; continue }
                    sha = hash(raw)
                    rendered = existing[path] == sha ? nil : try AppleDocC.render(json(raw), path: path)
                } catch {
                    // Keep the last usable copy when Apple is temporarily unavailable.
                    stale.removeValue(forKey: path)
                    failed += 1
                    continue
                }
                stale.removeValue(forKey: path)
                if let rendered {
                    try store.save(rendered, sha: sha, source: "crawl")
                    updated += 1
                } else {
                    try store.markCrawled(path: path, sha: sha)
                }
            }
            Progress.report(offset + batch.count, of: paths.count)
            try check()
        }

        let finished = try store.finishIndex(framework, stale: stale, failed: failed)
        return ["framework": framework, "listed": paths.count, "updated": updated, "removed": finished.removed,
                "missing": missing, "failed": failed, "pages": finished.pages]
    }

    static func refreshStale() {
        guard FileManager.default.fileExists(atPath: AppleDocsStore.path.path) else { return }
        do {
            let store = try AppleDocsStore()
            let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
            guard let framework = try store.staleFramework(before: cutoff) else { return }
            let token = BridgeLoad.begin(tool: "keepwarm_appledocs", caller: nil)
            var failed = true
            defer { BridgeLoad.end(token, isError: failed) }
            do {
                let outcome = try index(framework, store: store)
                failed = (outcome.int("failed") ?? 0) > 0
                if failed { Log.warn("Apple documentation refresh kept cached copies after fetch failures") }
            } catch is IndexInProgress {
                failed = false
            }
        } catch {
            Log.warn("Apple documentation refresh failed")
        }
    }

    private static func hash(_ raw: Data) -> String {
        SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
    }

    private static func json(_ raw: Data) throws -> JSONObject {
        guard let value = (try? JSONSerialization.jsonObject(with: raw)) as? JSONObject else {
            throw ToolError("Apple returned invalid documentation JSON.")
        }
        return value
    }
}

final class AppleDocsNetwork: NSObject, URLSessionTaskDelegate {
    private static let timeout: TimeInterval = 60
    static let crawlPageBudget: TimeInterval = timeout
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: AppleDocsNetwork(), delegateQueue: nil)
    }()

    static func navigator(_ framework: String) throws -> Data? {
        guard let id = AppleDocC.frameworkID(framework) else { throw ToolError("Invalid Apple framework ID.") }
        return try fetch("/index/" + id)
    }

    static func page(_ path: String) throws -> Data? {
        guard AppleDocC.isDocPath(path) else { throw ToolError("Invalid Apple documentation path.") }
        return try fetch(path + ".json")
    }

    static func crawlPage(_ path: String) throws -> Data? {
        guard AppleDocC.isDocPath(path) else { throw ToolError("Invalid Apple documentation path.") }
        let deadline = DispatchTime.now() + crawlPageBudget
        for delay in [1.0, 2.0, 4.0] {
            do { return try fetch(path + ".json", until: deadline) }
            catch {
                guard DispatchTime.now() + delay < deadline else { throw error }
                Thread.sleep(forTimeInterval: delay)
            }
        }
        return try fetch(path + ".json", until: deadline)
    }

    private static func fetch(_ endpoint: String, until deadline: DispatchTime = .now() + timeout) throws -> Data? {
        guard let url = URL(string: AppleDocC.base + "/tutorials/data" + endpoint,
                            encodingInvalidCharacters: false) else {
            throw ToolError("Invalid Apple documentation URL.")
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 "
                         + "(KHTML, like Gecko) Version/17.5 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        let done = DispatchSemaphore(value: 0)
        let result = MapsTools.ResultBox<Data?>()
        let task = session.dataTask(with: request) { data, response, error in
            switch (error, (response as? HTTPURLResponse)?.statusCode, data) {
            case (nil, 404, _): result.set(.success(nil))
            case (nil, 200, let data?): result.set(.success(data))
            case (nil, let status?, _): result.set(.failure(ToolError("Apple documentation returned HTTP \(status).")))
            default: result.set(.failure(ToolError("Could not reach Apple documentation.")))
            }
            done.signal()
        }
        task.resume()
        guard done.wait(timeout: deadline) == .success else {
            task.cancel()
            throw ToolError("Apple documentation request timed out.")
        }
        return try result.get()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(Self.allowsRedirect) == true ? request : nil)
    }

    static func allowsRedirect(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.scheme == "https", parts.host == "developer.apple.com",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil, parts.percentEncodedPath.hasPrefix("/tutorials/data") else {
            return false
        }
        let endpoint = parts.percentEncodedPath.dropFirst("/tutorials/data".count).lowercased()
        return endpoint.hasPrefix("/index/")
            ? AppleDocC.frameworkID(String(endpoint.dropFirst("/index/".count))) != nil
            : endpoint.hasSuffix(".json") && AppleDocC.isDocPath(String(endpoint.dropLast(5)))
    }
}
