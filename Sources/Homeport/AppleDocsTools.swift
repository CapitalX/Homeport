import CryptoKit
import Foundation

enum AppleDocsTools {
    static let all: [Tool] = [
        Tool(name: "appledocs_search",
             description: "Search results come live from Apple Developer documentation (developer.apple.com).",
             inputSchema: Schema.object([
                "query": Schema.string("Symbol such as Array or natural-language keywords"),
                "framework": Schema.string("Optional framework ID, such as swift or foundation"),
                "limit": Schema.integer("Maximum results, default 8 and capped at 25")
             ], required: ["query"]),
             handler: { try search($0) }),
        Tool(name: "appledocs_get",
             description: "Read Apple Developer documentation as Markdown live from developer.apple.com. "
                + "Serves cached pages up to 24 hours old and shows fetchedAt. Use live: true to force a fresh read. "
                + "An expired copy can be returned if Apple is unavailable.",
             inputSchema: Schema.object([
                "ref": Schema.string("Apple or Sosumi URL, doc:// identifier, documentation path, or framework ID"),
                "live": Schema.boolean("Fetch a fresh copy from Apple even if already cached")
             ], required: ["ref"]),
             handler: { try get($0, store: AppleDocsStore()) })
    ]

    static func get(_ args: JSONObject, store: AppleDocsStore, fetch: (String) throws -> Data? = AppleDocsNetwork.page) throws -> JSONObject {
        let ref = try requireString(args, "ref", "an Apple documentation URL, path or framework ID")
        let hint = "Use appledocs_search to find the page by symbol or keywords."
        guard let path = AppleDocC.normalize(ref) else { throw ToolError("Invalid Apple documentation reference.", hint: hint) }
        let cached = try store.lookup(path: path)
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        let fresh = cached.flatMap { ISO8601DateFormatter().date(from: $0.fetchedAt) }.map { $0 > cutoff } ?? false
        if let cached, fresh, args.bool("live") != true {
            return cached.doc.result(cached: true, fetchedAt: cached.fetchedAt)
        }

        let raw: Data?
        do {
            raw = try fetch(path)
        } catch {
            guard let cached, !fresh else { throw error }
            var result = cached.doc.result(cached: true, fetchedAt: cached.fetchedAt)
            result["stale"] = true
            result["Hint"] = "Apple could not be reached. This copy is from the cache."
            return result
        }
        guard let raw else {
            if cached != nil { try store.remove(path: path) }
            throw ToolError("Apple documentation page not found.", hint: hint)
        }
        let doc = try AppleDocC.render(json(raw), path: path)
        let sha = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        let fetchedAt = try store.save(doc, sha: sha)
        return doc.result(cached: false, fetchedAt: fetchedAt)
    }

    static func search(_ args: JSONObject, fetch: (URLRequest) throws -> Data? = AppleDocsNetwork.fetch) throws -> JSONObject {
        let query = try requireString(args, "query", "a symbol or keywords").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw ToolError("Provide a symbol or keywords to search.") }
        var prefix: String?
        if let input = args.string("framework"), !input.isEmpty {
            guard let framework = AppleDocC.frameworkID(input) else { throw ToolError("Invalid Apple framework ID.") }
            prefix = "/documentation/" + framework + "/"
        }
        let limit = min(max(args.int("limit") ?? 8, 1), 25)
        do {
            guard let data = try fetch(AppleDocsNetwork.searchRequest(query)) else {
                throw ToolError("Apple documentation search was unavailable.")
            }
            let items = try searchItems(data)
            var seen: Set<String> = []
            var rows: [JSONObject] = []
            for item in items {
                let value = item.object("value") ?? item
                guard let metadata = value.object("metadata"), let title = metadata.string("title"), !title.isEmpty else {
                    continue
                }
                let urlKey: String
                switch metadata.string("metadataKind") {
                case "documentation": urlKey = "permalink"
                case "webPage": urlKey = "sourceURL"
                default: continue
                }
                guard let raw = metadata.string(urlKey), let url = URLComponents(string: raw),
                      url.scheme == "https", url.host == "developer.apple.com",
                      url.user == nil, url.password == nil, url.port == nil else { continue }
                let path = url.percentEncodedPath.lowercased()
                guard AppleDocC.isDocPath(path), prefix.map({ path.hasPrefix($0) }) ?? true,
                      seen.insert(path).inserted else { continue }
                rows.append(["title": title, "kind": metadata.string("kind") ?? "documentation",
                             "framework": AppleDocC.framework(of: path), "path": path,
                             "url": AppleDocC.base + path, "abstract": metadata.string("description") ?? ""])
                if rows.count == limit { break }
            }
            return ["query": query, "results": rows]
        } catch {
            throw ToolError((error as? ToolError)?.message ?? "Could not reach Apple documentation search.",
                            hint: "Open the framework’s root page with appledocs_get (for example, ref \"swiftui\") and follow its Topics links.")
        }
    }

    // Apple's JSONL format includes complete quick results and patches to a streamed JSON object.
    // The search protocol follows Sosumi (see THIRD_PARTY_NOTICES.md).
    private static func searchItems(_ raw: Data) throws -> [JSONObject] {
        var items: [JSONObject] = []
        var stream: [UInt16] = []
        var hasSearchEvent = false
        for line in raw.split(separator: 0x0A) {
            guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) else { continue }
            let event = try json(line)
            switch event.string("kind") {
            case "quickSearch":
                hasSearchEvent = true
                items += event.object("response")?["results"] as? [JSONObject] ?? []
            case "search":
                hasSearchEvent = true
                guard let diff = event.object("diff") else { continue }
                stream.removeLast(min(max(diff.int("removeLast") ?? 0, 0), stream.count))
                if let addition = diff.string("append") { stream.append(contentsOf: addition.utf16) }
            case "quickSearchFinished", "searchFinished": hasSearchEvent = true
            case "error": throw ToolError("Apple documentation search failed.")
            default: continue
            }
        }
        guard hasSearchEvent else { throw ToolError("Apple returned no documentation search response.") }
        if !stream.isEmpty {
            let value = try json(Data(String(decoding: stream, as: UTF16.self).utf8))
            items += value["results"] as? [JSONObject] ?? []
        }
        return items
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
    private static let searchURL = URL(string: "https://devintserv.msc.sbz.apple.com/api/v1/query")!
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.5 Safari/605.1.15"
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: AppleDocsNetwork(), delegateQueue: nil)
    }()

    static func searchRequest(_ query: String) -> URLRequest {
        var request = URLRequest(url: searchURL, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/jsonl", forHTTPHeaderField: "Accept")
        request.setValue(AppleDocC.base, forHTTPHeaderField: "Origin")
        request.setValue(AppleDocC.base + "/search/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = JSON.line(["text": query, "targetResultLocale": "en", "includedResponses": ["quickSearch", "search"]])
        return request
    }

    static func page(_ path: String) throws -> Data? {
        guard AppleDocC.isDocPath(path),
              let url = URL(string: AppleDocC.base + "/tutorials/data" + path + ".json", encodingInvalidCharacters: false) else {
            throw ToolError("Invalid Apple documentation URL.")
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return try fetch(request)
    }

    static func fetch(_ request: URLRequest) throws -> Data? {
        guard let url = request.url, url == searchURL || allowsRedirect(url) else {
            throw ToolError("Invalid Apple documentation URL.")
        }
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
        guard done.wait(timeout: .now() + timeout) == .success else {
            task.cancel()
            throw ToolError("Apple documentation request timed out.")
        }
        return try result.get()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let origin = task.originalRequest?.url, origin != Self.searchURL else {
            completionHandler(nil)
            return
        }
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
