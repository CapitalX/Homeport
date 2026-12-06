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

    func testChunksPreserveHeadingHierarchyAndIgnoreHeadingsInCode() {
        let body = """
        # Array

        ## Creating

        ````swift
        # code comment
        ```
        ## still in code
        ````

        ###### Details

        ## Iterating
        \(String(repeating: "x", count: 3_300))
        """
        let chunks = AppleDocsStore.chunks(body)
        XCTAssertEqual(chunks.map(\.heading), ["Array", "Array > Creating", "Array > Creating > Details",
                                                  "Array > Iterating", "Array > Iterating"])
        XCTAssertTrue(chunks[1].text.contains("## still in code"))
        XCTAssertTrue(chunks.allSatisfy { $0.text.count <= 3_200 })
    }

    func testSearchLeadsWithSymbolAndFiltersFrameworkAndKind() throws {
        let store = try makeStore()
        let empty = try AppleDocsTools.search(["query": "Array"], store: store)
        XCTAssertEqual((empty["results"] as? [JSONObject])?.count, 0)
        XCTAssertTrue(empty.string("Hint")?.contains("appledocs_frameworks") == true)

        let array = try makeDoc("Array", at: arrayPath, kind: "struct",
                                text: "Store ordered elements.", headings: ["Capacity", "Iterating", "Indexing"])
        let session = try makeDoc("URLSession", at: sessionPath, kind: "class",
                                  text: "Array Array Array network requests.")
        try store.save(array, sha: "array", source: "crawl")
        try store.save(session, sha: "session", source: "live")

        let results = try AppleDocsTools.search(["query": "Array"], store: store)
        let rows = try XCTUnwrap(results["results"] as? [JSONObject])
        XCTAssertEqual(rows.first?.string("path"), arrayPath)
        XCTAssertEqual(rows.filter { $0.string("path") == arrayPath }.count, 2)
        XCTAssertTrue(rows.contains { $0.string("path") == sessionPath })
        XCTAssertNil(results["Hint"])
        let filtered = try store.search("Array", framework: "Foundation", kind: "class", limit: 8)
        XCTAssertEqual(filtered.map { $0.string("path") }, [sessionPath])
        XCTAssertTrue(try store.search("Array", framework: "Foundation", kind: "struct", limit: 8).isEmpty)
        XCTAssertEqual(try store.search("network absent requests", framework: nil, kind: nil, limit: 8).first?.string("path"),
                       sessionPath)
        XCTAssertNoThrow(try store.search("Array\" NEAR(*network)", framework: nil, kind: nil, limit: 8))
    }

    func testGetCachesLivePagesAndResolvesOverloadedSymbol() throws {
        let store = try makeStore()
        let path = arrayPath + "/append(_:)"
        let large = String(repeating: "a", count: 60_010)
        let raw = JSON.line(page("append(_:)", kind: "method", text: large))
        let fetched = try AppleDocsTools.get(["ref": "swift/array/append(_:)"], store: store) { resolved in
            XCTAssertEqual(resolved, path)
            return raw
        }
        XCTAssertEqual(fetched.bool("cached"), false)
        XCTAssertEqual(fetched.string("body")?.count, 60_000)
        XCTAssertTrue(fetched.string("body")?.hasSuffix("[truncated]") == true)
        let cached = try AppleDocsTools.get(["ref": "append"], store: store) { _ in
            XCTFail("Cached lookup made a network request")
            return nil
        }
        XCTAssertEqual(cached.bool("cached"), true)
        XCTAssertEqual(cached.string("path"), path)
        let live = try AppleDocsTools.get(["ref": "append(_:)", "live": true], store: store) { resolved in
            XCTAssertEqual(resolved, path)
            return JSON.line(self.page("append(_:)", kind: "method", text: "Adds an element."))
        }
        XCTAssertEqual(live.bool("cached"), false)
        XCTAssertTrue(live.string("body")?.contains("Adds an element.") == true)
        XCTAssertTrue(try store.search("Adds element", framework: nil, kind: nil, limit: 1).first?.string("path") == path)
        XCTAssertThrowsError(try AppleDocsTools.get(["ref": "swift/absent"], store: store) { _ in nil }) {
            XCTAssertTrue(($0 as? ToolError)?.hint?.contains(self.missingHint) == true)
        }
        XCTAssertThrowsError(try AppleDocsTools.get(["ref": "https://evil.example/documentation/Swift"], store: store) { _ in
            XCTFail("Invalid URL made a network request")
            return nil
        })
    }

    func testCrawlRefreshesChangedPagesKeepsFailuresAndRemovesStaleHits() throws {
        let store = try makeStore()
        let root = "/documentation/swift"
        let invalid = root + "/invalid"
        let missing = root + "/missing"
        let stale = root + "/stale"
        let enumPath = root + "/optional"
        let unchanged = JSON.line(page("Array", kind: "struct", text: "Ordered elements."))
        let pages: [String: Data] = [root: JSON.line(page("Swift", text: "Standard library.")), arrayPath: unchanged,
                                     enumPath: JSON.line(page("Optional", kind: "enum", text: "A new value."))]
        let tree: JSONObject = ["interfaceLanguages": [
            "swift": [["path": root, "children": [["path": arrayPath + "#overview"], ["path": enumPath], ["path": invalid],
                                                  ["path": missing], ["path": sessionPath], ["path": root + "/%2e%2e"]]]],
            "occ": [["path": arrayPath]]
        ]]
        XCTAssertThrowsError(try AppleDocsTools.index("..", store: store, navigator: { _ in
            XCTFail("Invalid framework made a network request")
            return nil
        }))
        XCTAssertThrowsError(try AppleDocC.navigatorPaths(["interfaceLanguages": [:]], framework: "swift"))
        func navigator(_: String) -> Data { JSON.line(tree) }
        func fetch(_ path: String) throws -> Data? {
            if path == invalid { throw ToolError("Temporary failure.") }
            return pages[path]
        }
        let first = try AppleDocsTools.index("swift", store: store, navigator: navigator, page: fetch)
        XCTAssertEqual(first.int("listed"), 5)
        XCTAssertEqual(first.int("updated"), 3)
        for (path, title) in [(missing, "Missing"), (stale, "Stale"), (invalid, "Invalid")] {
            try store.save(makeDoc(title, at: path, text: "Unique marker \(title)."), sha: path, source: "live")
        }
        let changed = JSON.line(page("Optional", kind: "enum", text: "An updated value."))
        let second = try AppleDocsTools.index("swift", store: store, navigator: navigator) { path in
            if path == enumPath { return changed }
            return try fetch(path)
        }
        for (field, count) in ["listed": 5, "updated": 1, "missing": 1, "failed": 1, "removed": 2, "pages": 4] {
            XCTAssertEqual(second.int(field), count, field)
        }
        let retained = try store.search("Unique marker", framework: "swift", kind: nil, limit: 8)
        XCTAssertEqual(Set(retained.compactMap { $0.string("path") }), [invalid])
        XCTAssertNotNil(try store.lookup(path: invalid, symbol: nil))
        XCTAssertNil(try store.lookup(path: stale, symbol: nil))
        XCTAssertNil(try store.lookup(path: missing, symbol: nil))
        let list = try store.frameworkList()
        let row = try XCTUnwrap((list["frameworks"] as? [JSONObject])?.first)
        XCTAssertEqual(row.string("name"), "swift")
        XCTAssertEqual(row.string("title"), "Swift")
        XCTAssertEqual(row.int("pages"), 4)
        XCTAssertNotNil(row.string("indexedAt"))
        XCTAssertEqual(row.string("lastError"), "1 pages failed to fetch")
        XCTAssertEqual(list.object("livePages")?.int("swift"), 1)
        XCTAssertEqual(try store.staleFramework(before: Date().addingTimeInterval(60)), "swift")
        XCTAssertNil(try store.staleFramework(before: Date().addingTimeInterval(-60)))
    }

    func testCacheCallsRespondWhileAnotherCallIsIndexing() throws {
        let cache = makeCachePath()
        let store = try AppleDocsStore(path: cache)
        try store.save(makeDoc("URLSession", at: sessionPath, text: "Network requests."), sha: "session", source: "live")

        let root = "/documentation/swift"
        let navigator = JSON.line(["interfaceLanguages": ["swift": [["path": root]]]])
        let doc = JSON.line(page("Swift", text: "Standard library."))
        let active = expectation(description: "crawl reached the page fetch")
        let finished = expectation(description: "crawl completed after release")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let tools = AppleDocsTools.tools(cache: cache, navigator: { _ in navigator }, page: { path in
            XCTAssertEqual(path, root)
            active.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 8), .success)
            return doc
        })
        let server = MCPServer(tools: tools, dispatcher: CallDispatcher(readBudget: 2))
        func request(_ name: String, _ args: JSONObject) -> JSONObject {
            ["jsonrpc": "2.0", "id": UUID().uuidString, "method": "tools/call",
             "params": ["name": name, "arguments": args]]
        }
        func call(_ name: String, _ args: JSONObject) throws -> (JSONObject, String) {
            let replied = expectation(description: "reply for \(name)")
            var result: JSONObject?
            server.dispatch(request(name, args)) { reply in
                result = reply?.object("result")
                replied.fulfill()
            }
            wait(for: [replied], timeout: 3)
            let received = try XCTUnwrap(result)
            let content = received["content"] as? [JSONObject]
            return (received, try XCTUnwrap(content?.first?.string("text")))
        }

        server.dispatch(request("appledocs_frameworks", ["action": "index", "framework": "swift"])) { reply in
            XCTAssertEqual(reply?.object("result")?.bool("isError"), false)
            finished.fulfill()
        }
        wait(for: [active], timeout: 1)

        let (search, searchText) = try call("appledocs_search", ["query": "URLSession"])
        XCTAssertEqual(search.bool("isError"), false)
        XCTAssertEqual((testPayload(searchText)?["results"] as? [JSONObject])?.first?.string("path"), sessionPath)
        let (list, listText) = try call("appledocs_frameworks", [:])
        XCTAssertEqual(list.bool("isError"), false)
        XCTAssertEqual(testPayload(listText)?.object("livePages")?.int("foundation"), 1)
        for framework in ["swift", "foundation"] {
            let (duplicate, message) = try call("appledocs_frameworks", ["action": "index", "framework": framework])
            XCTAssertEqual(duplicate.bool("isError"), true)
            XCTAssertTrue(message.contains("Already indexing swift."), message)
        }

        release.signal()
        wait(for: [finished], timeout: 1)
    }

    private func makeCachePath() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("appledocs.sqlite")
    }

    private func makeStore() throws -> AppleDocsStore {
        try AppleDocsStore(path: makeCachePath())
    }

    private func makeDoc(_ title: String, at path: String, kind: String = "article", text: String,
                         headings: [String] = []) throws -> AppleDoc {
        try AppleDocC.render(page(title, kind: kind, text: text, headings: headings), path: path)
    }

    private func page(_ title: String, kind: String = "article", text: String, headings: [String] = []) -> JSONObject {
        let content: [JSONObject] = headings.map { ["type": "heading", "level": 2, "text": $0] }
        return ["kind": "symbol", "metadata": ["title": title, "symbolKind": kind],
                "abstract": [["type": "text", "text": text]],
                "primaryContentSections": [["kind": "content", "content": content]]]
    }
}
