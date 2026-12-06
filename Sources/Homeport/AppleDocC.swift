import Foundation

struct AppleDoc {
    let path: String
    let title: String
    let kind: String
    let roleHeading: String
    let platforms: String
    let abstract: String
    let deprecated: Bool
    let beta: Bool
    let body: String

    var framework: String {
        let parts = path.split(separator: "/")
        return parts.first == "design" ? "design" : parts.dropFirst().first.map(String.init) ?? ""
    }

    var url: String { AppleDocC.base + path }

    func result(cached: Bool) -> JSONObject {
        let marker = "\n\n[truncated]"
        let excerpt = String(body.prefix(60_000))
        let text = excerpt == body ? excerpt : String(excerpt.dropLast(marker.count)) + marker
        return ["path": path, "title": title, "kind": kind, "framework": framework,
                "platforms": platforms, "abstract": abstract, "deprecated": deprecated,
                "beta": beta, "url": url, "body": text, "cached": cached]
    }
}

enum AppleDocC {
    static let base = "https://developer.apple.com"
    private static let pathPattern = #"\A/(documentation|design)(/[a-z0-9_().:~%,+=\-]+)*\z"#

    static func frameworkID(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value != "..", value.range(of: #"\A[a-z0-9_.-]{2,64}\z"#, options: .regularExpression) != nil else {
            return nil
        }
        return value
    }

    static func isDocPath(_ path: String) -> Bool {
        guard path.range(of: pathPattern, options: .regularExpression) != nil else { return false }
        // Reject encoded path separators and dot segments before URLSession can normalize them.
        return path.split(separator: "/").allSatisfy { segment in
            guard let decoded = segment.removingPercentEncoding, decoded != ".", decoded != "..",
                  decoded.rangeOfCharacter(from: .controlCharacters) == nil,
                  !decoded.contains("/"), !decoded.contains("\\") else { return false }
            // Disallow nested escapes that a server might decode a second time.
            return decoded.range(of: #"%[0-9a-fA-F]{2}"#, options: .regularExpression) == nil
        }
    }

    static func normalize(_ ref: String) -> String? {
        var path = ref.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        path = String(path.prefix { $0 != "?" && $0 != "#" })
        if let separator = path.range(of: "://") {
            let scheme = path[..<separator.lowerBound]
            let rest = path[separator.upperBound...]
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            let authority = rest[..<slash]
            switch scheme {
            case "http", "https":
                guard authority == "developer.apple.com" || authority == "sosumi.ai" else { return nil }
            case "doc":
                guard authority.range(of: #"\A[a-z0-9_.-]+\z"#, options: .regularExpression) != nil else { return nil }
            default: return nil
            }
            path = String(rest[slash...])
        }
        guard !path.isEmpty, !path.hasPrefix("//") else { return nil }
        if !path.hasPrefix("/") { path = "/" + path }
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasPrefix("/tutorials/data/") { path.removeFirst("/tutorials/data".count) }
        if path.hasSuffix(".json") { path.removeLast(5) }
        guard !path.isEmpty else { return nil }
        if path != "/documentation", path != "/design",
           !path.hasPrefix("/documentation/"), !path.hasPrefix("/design/") {
            path = "/documentation" + path
        }
        return isDocPath(path) ? path : nil
    }

    static func navigatorPaths(_ doc: JSONObject, framework: String) throws -> [String] {
        let trees = (doc.object("interfaceLanguages") ?? [:]).values.compactMap { $0 as? [JSONObject] }
        let root = "/documentation/\(framework)"
        var paths: Set<String> = []
        var pending = trees.flatMap { $0 }
        while let node = pending.popLast() {
            if let raw = node.string("path"), let path = normalize(raw),
               path == root || path.hasPrefix(root + "/") {
                paths.insert(path)
            }
            pending.append(contentsOf: node["children"] as? [JSONObject] ?? [])
        }
        guard !paths.isEmpty else { throw ToolError("Apple returned an empty or invalid navigator index.") }
        paths.insert(root)
        return paths.sorted()
    }

    static func render(_ doc: JSONObject, path: String) throws -> AppleDoc {
        guard let metadata = doc.object("metadata"), doc.string("kind") != nil else {
            throw ToolError("Apple returned an invalid documentation page.")
        }
        return Renderer(references: doc["references"] as? [String: JSONObject] ?? [:])
            .render(doc, metadata: metadata, path: path)
    }

    private struct Renderer {
        let references: [String: JSONObject]

        func reference(_ id: String, override: String = "") -> String {
            let ref = references[id] ?? [:]
            var title = override.isEmpty ? ref.string("title") ?? id.split(separator: "/").last.map(String.init) ?? "" : override
            if ref.string("kind") == "symbol", !title.hasPrefix("`") { title = code(title) }
            guard let url = ref.string("url"), !url.isEmpty else { return title }
            return link(title, to: url)
        }

        func link(_ title: String, to url: String) -> String {
            let destination = url.hasPrefix("/") ? AppleDocC.base + url : url
            return "[\(title)](\(destination))"
        }

        func inline(_ value: Any?) -> String {
            (value as? [JSONObject] ?? []).map { item in
                let inner = inline(item["inlineContent"])
                switch item.string("type") {
                case "text": return item.string("text") ?? ""
                case "codeVoice": return code(item.string("code") ?? "")
                case "reference":
                    let override = inline(item["overridingTitleInlineContent"])
                    return reference(item.string("identifier") ?? "",
                                     override: override.isEmpty ? item.string("overridingTitle") ?? "" : override)
                case "emphasis", "newTerm": return "*\(inner)*"
                case "strong", "inlineHead": return "**\(inner)**"
                case "link":
                    guard let url = item.string("destination") else { return inner }
                    return link(item.string("title") ?? url, to: url)
                case "image":
                    return references[item.string("identifier") ?? ""]?.string("alt").map { "[Image: \($0)]" } ?? ""
                default: return inner
                }
            }.joined()
        }

        func blocks(_ value: Any?) -> String {
            (value as? [JSONObject] ?? []).map(block).filter { !$0.isEmpty }.joined(separator: "\n\n")
        }

        func block(_ item: JSONObject) -> String {
            switch item.string("type") {
            case "heading":
                return String(repeating: "#", count: min(max(item.int("level") ?? 2, 2), 6)) + " " + (item.string("text") ?? "")
            case "paragraph", "small": return inline(item["inlineContent"])
            case "codeListing": return fence((item.stringArray("code") ?? []).joined(separator: "\n"), language: item.string("syntax") ?? "")
            case "unorderedList", "orderedList":
                let start = item.int("start") ?? 1
                return (item["items"] as? [JSONObject] ?? []).enumerated().map { offset, row in
                    let prefix = item.string("type") == "orderedList" ? "\(start.addingReportingOverflow(offset).partialValue). " : "- "
                    return indent(blocks(row["content"]), prefix: prefix)
                }.joined(separator: "\n")
            case "aside":
                let name = item.string("name") ?? (item.string("style") ?? "note").capitalized
                return "**\(name):** \(blocks(item["content"]))".components(separatedBy: "\n")
                    .map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
            case "table": return table(item)
            case "termList":
                return (item["items"] as? [JSONObject] ?? []).map { row in
                    let term = inline(row.object("term")?["inlineContent"])
                    let definition = blocks(row.object("definition")?["content"]).replacingOccurrences(of: "\n\n", with: " ")
                    return "- **\(term)**: \(definition)"
                }.joined(separator: "\n")
            case "row":
                return (item["columns"] as? [JSONObject] ?? []).map { blocks($0["content"]) }.joined(separator: "\n\n")
            case "tabNavigator":
                return (item["tabs"] as? [JSONObject] ?? []).map { tab in
                    "**\(tab.string("title") ?? "")**\n\n\(blocks(tab["content"]))"
                }.joined(separator: "\n\n")
            case "links":
                return (item.stringArray("items") ?? []).map { "- " + reference($0) }.joined(separator: "\n")
            case "thematicBreak": return "---"
            default: return blocks(item["content"])
            }
        }

        func table(_ item: JSONObject) -> String {
            let rows = (item["rows"] as? [[[JSONObject]]] ?? []).map { row in
                row.map { blocks($0).replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "|", with: "\\|") }
            }
            guard let width = rows.map(\.count).max(), width > 0 else { return "" }
            let hasHeader = item.string("header") == "row" || item.string("header") == "both"
            func line(_ cells: [String]) -> String {
                let padded = cells + Array(repeating: "", count: width - cells.count)
                return "| " + padded.joined(separator: " | ") + " |"
            }
            return ([line(hasHeader ? rows[0] : []), "|" + String(repeating: "---|", count: width)]
                    + rows.dropFirst(hasHeader ? 1 : 0).map(line)).joined(separator: "\n")
        }

        func render(_ doc: JSONObject, metadata: JSONObject, path: String) -> AppleDoc {
            let title = metadata.string("title") ?? path.split(separator: "/").last.map(String.init) ?? path
            let abstract = inline(doc["abstract"])
            let availability = metadata["platforms"] as? [JSONObject] ?? []
            let platforms = availability.map(platform).joined(separator: ", ")
            let modules = (metadata["modules"] as? [JSONObject] ?? []).compactMap { $0.string("name") }
            let subtitle = [metadata.string("roleHeading") ?? "", modules.joined(separator: ", ")]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            let deprecation = blocks(doc["deprecationSummary"]).replacingOccurrences(of: "\n", with: " ")

            var header = ["# \(title)"]
            if !subtitle.isEmpty { header.append("*\(subtitle)*") }
            if !platforms.isEmpty { header.append("Platforms: " + platforms) }
            header.append("Source: " + AppleDocC.base + path)
            var sections = [header.joined(separator: "\n"), abstract]
            if !deprecation.isEmpty { sections.append("> **Deprecated:** " + deprecation) }
            sections += (doc["primaryContentSections"] as? [JSONObject] ?? []).map(section)
            for (key, heading) in [("topicSections", "Topics"), ("relationshipsSections", "Relationships"),
                                   ("seeAlsoSections", "See Also")] {
                if let groups = doc[key] as? [JSONObject], !groups.isEmpty {
                    sections.append("## " + heading)
                    sections += groups.map { group in
                        let rows = (group.stringArray("identifiers") ?? []).map { id in
                            let ref = references[id] ?? [:]
                            let summary = inline(ref["abstract"])
                            let deprecated = ref.bool("deprecated") == true ? " (deprecated)" : ""
                            return "- " + reference(id) + deprecated + (summary.isEmpty ? "" : " — " + summary)
                        }.joined(separator: "\n")
                        if let title = group.string("title"), !title.isEmpty { return "### \(title)\n\n" + rows }
                        return rows
                    }
                }
            }
            return AppleDoc(path: path, title: title,
                            kind: metadata.string("symbolKind") ?? metadata.string("role") ?? doc.string("kind") ?? "",
                            roleHeading: metadata.string("roleHeading") ?? "", platforms: platforms, abstract: abstract,
                            deprecated: doc.array("deprecationSummary")?.isEmpty == false || availability.contains(where: isDeprecated),
                            beta: availability.contains { $0.bool("beta") == true },
                            body: sections.filter { !$0.isEmpty }.joined(separator: "\n\n") + "\n")
        }

        func section(_ item: JSONObject) -> String {
            switch item.string("kind") {
            case "declarations":
                let declarations = (item["declarations"] as? [JSONObject] ?? []).map { declaration in
                    fence(tokens(declaration["tokens"]),
                          language: declaration.stringArray("languages")?.contains("occ") == true ? "objc" : "swift")
                }
                return (["## Declaration"] + declarations).joined(separator: "\n\n")
            case "parameters":
                let rows = (item["parameters"] as? [JSONObject] ?? []).map { parameter in
                    indent(blocks(parameter["content"]), prefix: "- \(code(parameter.string("name") ?? "")): ")
                }
                return "## Parameters\n\n" + rows.joined(separator: "\n")
            case "properties", "possibleValues":
                let properties = item.string("kind") == "properties"
                let title = item.string("title") ?? (properties ? "Properties" : "Possible Values")
                let rows = (item[properties ? "items" : "values"] as? [JSONObject] ?? []).map { value in
                    let type = tokens(value["type"])
                    let description = blocks(value["content"]).replacingOccurrences(of: "\n\n", with: " ")
                    return "- " + code(value.string("name") ?? "") + (type.isEmpty ? "" : " (\(type))")
                        + (description.isEmpty ? "" : ": \(description)")
                }
                return "## \(title)\n\n" + rows.joined(separator: "\n")
            default: return blocks(item["content"])
            }
        }

        func isDeprecated(_ platform: JSONObject) -> Bool {
            platform.bool("deprecated") == true || platform.string("deprecatedAt") != nil
        }

        func platform(_ item: JSONObject) -> String {
            var result = item.string("name") ?? ""
            if let version = item.string("introducedAt") { result += " \(version)+" }
            if isDeprecated(item) {
                result += " (deprecated" + (item.string("deprecatedAt").map { " " + $0 } ?? "") + ")"
            }
            if item.bool("beta") == true { result += " (beta)" }
            return result
        }

        func tokens(_ value: Any?) -> String {
            (value as? [JSONObject] ?? []).compactMap { $0.string("text") }.joined()
        }

        func fence(_ text: String, language: String) -> String {
            let ticks = String(repeating: "`", count: max(3, longestTicks(text) + 1))
            return "\(ticks)\(language)\n\(text)\n\(ticks)"
        }

        func code(_ text: String) -> String {
            let ticks = String(repeating: "`", count: longestTicks(text) + 1)
            let pad = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
            return ticks + pad + text + pad + ticks
        }

        func longestTicks(_ text: String) -> Int {
            text.utf8.split(whereSeparator: { $0 != 96 }).map(\.count).max() ?? 0
        }

        func indent(_ text: String, prefix: String) -> String {
            let lines = text.components(separatedBy: "\n")
            let padding = String(repeating: " ", count: prefix.count)
            return ([prefix + lines[0]] + lines.dropFirst().map { $0.isEmpty ? "" : padding + $0 }).joined(separator: "\n")
        }
    }
}
