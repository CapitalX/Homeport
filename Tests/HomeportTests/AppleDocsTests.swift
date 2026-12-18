import SQLite3
import XCTest
@testable import Homeport

final class AppleDocsTests: XCTestCase {
    private let arrayPath = "/documentation/swift/array"
    private let sessionPath = "/documentation/foundation/urlsession"
    private let linkID = "doc://com.apple.swift/documentation/Swift/Array/append(_:)"
    private let missingHint = "Use appledocs_search"

    func testNormalizeReferencesAndRejectTraversal() {
        for ref in [" https://developer.apple.com/documentation/Swift/Array#Overview ",
                    "https://sosumi.ai/documentation/swift/array",
                    "doc://com.apple.swift/documentation/Swift/Array",
                    "/documentation/Swift/Array/", "Swift/Array",
                    "https://developer.apple.com/tutorials/data/documentation/swift/array.json?ignored=yes",
                    "/documentation/swift/array?ignored=https://evil.example/"] {
            XCTAssertEqual(AppleDocC.normalize(ref), arrayPath, ref)
        }
        XCTAssertEqual(AppleDocC.normalize("Array"), "/documentation/array")
        XCTAssertEqual(AppleDocC.normalize("/design/Human-Interface-Guidelines"), "/design/human-interface-guidelines")
        XCTAssertEqual(AppleDocC.normalize("swift/array/append(_:)"), arrayPath + "/append(_:)")
        XCTAssertEqual(AppleDocC.normalize("swift/array/%2B(_:_:)"), arrayPath + "/%2b(_:_:)")
        for ref in ["https://evil.example/documentation/swift/array", "https://developer.apple.com.evil.example/documentation/swift",
                    "https://developer.apple.com:444/documentation/swift", "https://developer.apple.com@example.com/documentation",
                    "//developer.apple.com/documentation/swift", "ftp://developer.apple.com/documentation/swift",
                    "/documentation/../array", "/documentation/%2e%2E/array", "/documentation/%252e%252e/array",
                    "/documentation/swift%2Farray", "/documentation/swift%5carray", "/documentation/swift%00array",
                    "/documentation/swift%array", "/documentation/swift/./array", "/", "?ignored=true", ""] {
            XCTAssertNil(AppleDocC.normalize(ref), ref)
        }
    }

    func testOnlyAppleDocCEndpointsCanReceiveRedirects() throws {
        let base = AppleDocC.base + "/tutorials/data"
        for valid in [base + "/index/swift", base + arrayPath + ".json",
                      base + "/design/human-interface-guidelines.json"] {
            XCTAssertTrue(AppleDocsNetwork.allowsRedirect(try XCTUnwrap(URL(string: valid))), valid)
        }
        for invalid in ["https://evil.example/tutorials/data/index/swift",
                        "http://developer.apple.com/tutorials/data/index/swift",
                        AppleDocC.base + arrayPath + ".json", base + "/index/../swift",
                        base + arrayPath + ".json?query=value", base + "/documentation/%2e%2e/index/swift.json",
                        base + "/documentation/swift%2farray.json"] {
            XCTAssertFalse(AppleDocsNetwork.allowsRedirect(try XCTUnwrap(URL(string: invalid))), invalid)
        }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = AppleDocsNetwork.searchRequest("Array")
        let task = session.dataTask(with: request)
        let destination = URLRequest(url: try XCTUnwrap(URL(string: base + arrayPath + ".json")))
        let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 302,
                                                    httpVersion: nil, headerFields: nil))
        AppleDocsNetwork().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                      newRequest: destination) { redirect in
            XCTAssertNil(redirect)
        }
    }

    func testDocCFixtureRendersMarkdown() throws {
        let raw = """
        {
          "kind": "symbol",
          "metadata": {
            "title": "Array", "symbolKind": "struct", "roleHeading": "Structure",
            "modules": [{"name": "Swift"}],
            "platforms": [{"name": "iOS", "introducedAt": "15.0", "deprecatedAt": "18.0", "beta": true}]
          },
          "abstract": [{"type": "text", "text": "An ordered collection."}],
          "deprecationSummary": [{"type": "paragraph", "inlineContent": [{"type": "text", "text": "Use the updated form."}]}],
          "primaryContentSections": [
            {"kind": "declarations", "declarations": [{"languages": ["swift"], "tokens": [{"text": "struct "}, {"text": "Array<Element>"}]}]},
            {"kind": "parameters", "parameters": [{"name": "element", "content": [
              {"type": "paragraph", "inlineContent": [{"type": "text", "text": "An item to append."}]}
            ]}]},
            {"kind": "content", "content": [
              {"type": "heading", "level": 2, "text": "Discussion"},
              {"type": "paragraph", "inlineContent": [
                {"type": "text", "text": "Call "}, {"type": "reference", "identifier": "\(linkID)"},
                {"type": "text", "text": " to add "}, {"type": "codeVoice", "code": "element"}, {"type": "text", "text": "."}
              ]},
              {"type": "codeListing", "syntax": "swift", "code": ["var items = [1]", "items.append(2)"]},
              {"type": "aside", "style": "note", "content": [
                {"type": "paragraph", "inlineContent": [{"type": "text", "text": "Order matters."}]}
              ]},
              {"type": "orderedList", "start": 2, "items": [{"content": [
                {"type": "paragraph", "inlineContent": [{"type": "strong", "inlineContent": [{"type": "text", "text": "Append an item"}]}]}
              ]}]},
              {"type": "table", "header": "row", "rows": [
                [[{"type": "paragraph", "inlineContent": [{"type": "text", "text": "Operation"}]}],
                 [{"type": "paragraph", "inlineContent": [{"type": "text", "text": "Cost"}]}]],
                [[{"type": "paragraph", "inlineContent": [{"type": "text", "text": "Append | Insert"}]}],
                 [{"type": "paragraph", "inlineContent": [{"type": "codeVoice", "code": "O(n)"}]}]]
              ]}
            ]}
          ],
          "topicSections": [{"title": "Adding Elements", "identifiers": ["\(linkID)"]}],
          "references": {"\(linkID)": {
             "title": "append(_:)", "kind": "symbol", "url": "/documentation/swift/array/append(_:)",
             "abstract": [{"type": "text", "text": "Adds an element."}]
          }}
        }
        """
        let doc = try AppleDocC.render(XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? JSONObject),
                                       path: arrayPath)
        let link = "[`append(_:)`](https://developer.apple.com/documentation/swift/array/append(_:))"
        for line in ["# Array", "*Structure · Swift*", "Platforms: iOS 15.0+ (deprecated 18.0) (beta)",
                     "> **Deprecated:** Use the updated form.", "## Declaration\n\n```swift\nstruct Array<Element>\n```",
                     "## Parameters\n\n- `element`: An item to append.", "## Discussion",
                     "Call \(link) to add `element`.", "```swift\nvar items = [1]\nitems.append(2)\n```",
                     "> **Note:** Order matters.", "2. **Append an item**",
                     "| Operation | Cost |\n|---|---|\n| Append \\| Insert | `O(n)` |",
                     "## Topics\n\n### Adding Elements\n\n- \(link) — Adds an element."] {
            XCTAssertTrue(doc.body.contains(line), line)
        }
        XCTAssertEqual(doc.abstract, "An ordered collection.")
        XCTAssertEqual(doc.kind, "struct")
        XCTAssertEqual(doc.framework, "swift")
        XCTAssertTrue(doc.deprecated)
        XCTAssertTrue(doc.beta)
    }

    func testSearchUsesFixedEndpointAndFiltersAppleDocResults() throws {
        let array = searchResult("Array", path: arrayPath, description: "An ordered collection.")
        let quick = [
            array,
            searchResult("Swift", path: "/documentation/swift"),
            searchResult("Apple Developer Search", path: "/search/"),
            searchResult("Array outside Apple", path: arrayPath, base: "https://example.com"),
            searchResult("Array invalid path", path: "/documentation/swift/%2farray")
        ]
        let streamed = [
            ["value": array],
            ["value": searchResult("ArraySlice", path: arrayPath + "slice")],
            ["value": searchResult("URLSession", path: sessionPath)],
            ["value": ["metadata": ["metadataKind": "webPage", "title": "Human Interface Guidelines",
                                     "sourceURL": AppleDocC.base + "/design/human-interface-guidelines"]]]
        ]
        let full = JSON.text(["results": streamed])
        let suffix = String(full.suffix(2))
        let patch = "🔍"
        let events: [JSONObject] = [
            ["kind": "quickSearch", "response": ["results": quick]],
            ["kind": "quickSearchFinished"],
            ["kind": "search", "diff": ["removeLast": 0, "append": String(full.dropLast(2)) + patch]],
            ["kind": "search", "diff": ["removeLast": patch.utf16.count, "append": suffix]],
            ["kind": "searchFinished"]
        ]
        let body = Data(events.map { String(decoding: JSON.line($0), as: UTF8.self) }.joined(separator: "\n").utf8)
        let query = "Array \"https://example.com/?x=y\""
        func fetch(_ request: URLRequest) throws -> Data? {
            XCTAssertEqual(request.url?.absoluteString, "https://devintserv.msc.sbz.apple.com/api/v1/query")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/jsonl")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), AppleDocC.base)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), AppleDocC.base + "/search/")
            let encoded = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? JSONObject)
            XCTAssertEqual(json.string("text"), query)
            XCTAssertEqual(json.string("targetResultLocale"), "en")
            XCTAssertEqual(json.stringArray("includedResponses"), ["quickSearch", "search"])
            return body
        }

        let result = try AppleDocsTools.search(["query": query], fetch: fetch)
        let rows = try XCTUnwrap(result["results"] as? [JSONObject])
        XCTAssertEqual(rows.compactMap { $0.string("title") }, ["Array", "Swift", "ArraySlice", "URLSession", "Human Interface Guidelines"])
        XCTAssertEqual(rows.first?.string("path"), arrayPath)
        XCTAssertEqual(rows.first?.string("url"), AppleDocC.base + arrayPath)
        XCTAssertEqual(rows.first?.string("kind"), "symbol")
        XCTAssertEqual(rows.first?.string("framework"), "swift")
        XCTAssertEqual(rows.first?.string("abstract"), "An ordered collection.")
        XCTAssertEqual(rows.last?.string("framework"), "design")

        let filtered = try AppleDocsTools.search(["query": query, "framework": "Swift"], fetch: fetch)
        XCTAssertEqual((filtered["results"] as? [JSONObject])?.compactMap { $0.string("title") }, ["Array", "ArraySlice"])
        let limited = try AppleDocsTools.search(["query": query, "limit": 1], fetch: fetch)
        XCTAssertEqual((limited["results"] as? [JSONObject])?.count, 1)
        let empty = try AppleDocsTools.search(["query": query]) { _ in JSON.line(["kind": "searchFinished"]) }
        XCTAssertEqual((empty["results"] as? [JSONObject])?.count, 0)
        XCTAssertThrowsError(try AppleDocsTools.search(["query": query]) { _ in throw URLError(.cannotConnectToHost) }) {
            let hint = ($0 as? ToolError)?.hint ?? ""
            XCTAssertTrue(hint.contains("appledocs_get"))
            XCTAssertTrue(hint.contains("swiftui"))
            XCTAssertTrue(hint.contains("Topics"))
        }
    }

    func testFreshCacheHitAndForcedLiveRead() throws {
        let store = try AppleDocsStore(path: makeCachePath())
        let root = "/documentation/swift"
        let original = try AppleDocC.render(page("Swift"), path: root)
        let stamp = try store.save(original, sha: "swift", fetchedAt: Date().addingTimeInterval(-23 * 60 * 60))
        let cached = try AppleDocsTools.get(["ref": "swift"], store: store) { _ in
            XCTFail("A fresh page should be read from the cache.")
            return nil
        }
        XCTAssertEqual(cached.bool("cached"), true)
        XCTAssertEqual(cached.string("path"), root)
        XCTAssertEqual(cached.string("fetchedAt"), stamp)

        let refreshed = try AppleDocsTools.get(["ref": "swift", "live": true], store: store) { path in
            XCTAssertEqual(path, root)
            return JSON.line(self.page("Swift", text: String(repeating: "a", count: 60_010)))
        }
        XCTAssertEqual(refreshed.bool("cached"), false)
        XCTAssertNotEqual(refreshed.string("fetchedAt"), stamp)
        XCTAssertEqual(refreshed.string("body")?.count, 60_000)
        XCTAssertTrue(refreshed.string("body")?.hasSuffix("[truncated]") == true)
        XCTAssertEqual(try store.lookup(path: root)?.fetchedAt, refreshed.string("fetchedAt"))
    }

    func testExpiredPageFallsBackOnFetchFailureAndRefreshesOnSuccess() throws {
        let store = try AppleDocsStore(path: makeCachePath())
        let original = try AppleDocC.render(page("Array", text: "An ordered collection."), path: arrayPath)
        let stamp = try store.save(original, sha: "array", fetchedAt: Date().addingTimeInterval(-25 * 60 * 60))
        let stale = try AppleDocsTools.get(["ref": "swift/array"], store: store) { path in
            XCTAssertEqual(path, self.arrayPath)
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(stale.bool("cached"), true)
        XCTAssertEqual(stale.bool("stale"), true)
        XCTAssertEqual(stale.string("fetchedAt"), stamp)
        XCTAssertTrue(stale.string("Hint")?.contains("Apple could not be reached") == true)
        XCTAssertEqual(try store.lookup(path: arrayPath)?.fetchedAt, stamp)

        let refreshed = try AppleDocsTools.get(["ref": "swift/array"], store: store) { path in
            XCTAssertEqual(path, self.arrayPath)
            return JSON.line(self.page("Array", text: "An updated collection."))
        }
        XCTAssertEqual(refreshed.bool("cached"), false)
        XCTAssertNil(refreshed["stale"])
        XCTAssertNotEqual(refreshed.string("fetchedAt"), stamp)
        XCTAssertTrue(refreshed.string("body")?.contains("An updated collection.") == true)
    }

    func testNotFoundDropsCachedCopyAndSuggestsLiveSearch() throws {
        let store = try AppleDocsStore(path: makeCachePath())
        let original = try AppleDocC.render(page("Array"), path: arrayPath)
        try store.save(original, sha: "array")
        XCTAssertThrowsError(try AppleDocsTools.get(["ref": "swift/array", "live": true], store: store) { _ in nil }) {
            XCTAssertTrue(($0 as? ToolError)?.hint?.contains(self.missingHint) == true)
        }
        XCTAssertNil(try store.lookup(path: arrayPath))

        try store.save(original, sha: "array")
        XCTAssertThrowsError(try AppleDocsTools.get(["ref": "Array"], store: store) { path in
            XCTAssertEqual(path, "/documentation/array")
            return nil
        }) {
            XCTAssertTrue(($0 as? ToolError)?.hint?.contains(self.missingHint) == true)
        }
        XCTAssertNotNil(try store.lookup(path: arrayPath))
    }

    func testOldCacheKeepsLivePagesAndRemovesCrawlTables() throws {
        let path = makeCachePath()
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var legacy: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &legacy), SQLITE_OK)
        let db = try XCTUnwrap(legacy)
        defer { sqlite3_close(db) }
        let schema = """
            CREATE TABLE frameworks(name TEXT PRIMARY KEY);
            CREATE TABLE docs(id INTEGER PRIMARY KEY, path TEXT, sha TEXT, framework TEXT, source TEXT, title TEXT,
                              kind TEXT, platforms TEXT, abstract TEXT, deprecated INTEGER, beta INTEGER,
                              url TEXT, body TEXT, fetched_at TEXT);
            CREATE TABLE chunks(id INTEGER PRIMARY KEY, doc_id INTEGER REFERENCES docs(id) ON DELETE CASCADE);
            CREATE VIRTUAL TABLE chunks_fts USING fts5(title);
            CREATE TRIGGER chunks_delete AFTER DELETE ON chunks BEGIN
                DELETE FROM chunks_fts WHERE rowid = OLD.id;
            END;
            INSERT INTO docs(path, source, title, body, fetched_at) VALUES
                ('/documentation/swift/array', 'live', 'Array', '# Array', '2026-01-01T00:00:00Z'),
                ('/documentation/foundation/urlsession', 'crawl', 'URLSession', '# URLSession', '2026-01-01T00:00:00Z');
            """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        let store = try AppleDocsStore(path: path)
        XCTAssertEqual(try store.lookup(path: arrayPath)?.doc.body, "# Array")
        XCTAssertEqual(try store.lookup(path: arrayPath)?.fetchedAt, "2026-01-01T00:00:00Z")
        XCTAssertNil(try store.lookup(path: sessionPath))
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type = 'table'", -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(String(cString: try XCTUnwrap(sqlite3_column_text(statement, 0))), "pages")
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

    private func makeCachePath() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("appledocs.sqlite")
    }

    private func page(_ title: String, text: String = "") -> JSONObject {
        ["kind": "symbol", "metadata": ["title": title, "symbolKind": "struct"],
         "abstract": [["type": "text", "text": text]]]
    }

    private func searchResult(_ title: String, path: String, base: String = AppleDocC.base,
                              description: String = "") -> JSONObject {
        ["metadata": ["metadataKind": "documentation", "title": title, "kind": "symbol",
                      "permalink": base + path, "description": description]]
    }
}
