import Foundation

/// One MCP tool: its advertised schema plus the handler that runs it.
struct Tool {
    let name: String
    let description: String
    let inputSchema: JSONObject
    let handler: (JSONObject) throws -> Any
    /// MCP tool annotations (readOnlyHint, destructiveHint, ...), derived from
    /// the scope tables by `MCPServer.init` rather than written per tool.
    var annotations: JSONObject? = nil

    var advertised: JSONObject {
        var out: JSONObject = [
            "name": name,
            "description": description,
            "inputSchema": inputSchema
        ]
        if let annotations { out["annotations"] = annotations }
        return out
    }
}

/// Small helpers for building JSON-Schema fragments without a wall of literals.
enum Schema {
    static func object(_ properties: [String: JSONObject], required: [String] = []) -> JSONObject {
        var schema: JSONObject = [
            "type": "object",
            "properties": properties,
            "additionalProperties": false
        ]
        if !required.isEmpty { schema["required"] = required }
        return schema
    }

    /// What every date argument accepts, so each tool does not describe it
    /// differently. `bridge_ping` reports the server's time zone and clock.
    static let dateForms = "ISO 8601 with offset (2026-03-01T09:00:00-05:00), "
        + "2026-03-01T09:00 or 2026-03-01 09:00 (server local time), or 2026-03-01 (a whole day)"

    static func date(_ description: String) -> JSONObject {
        ["type": "string", "description": description + ". Accepts " + dateForms + "."]
    }

    static func string(_ description: String, enumValues: [String]? = nil) -> JSONObject {
        var s: JSONObject = ["type": "string", "description": description]
        if let e = enumValues { s["enum"] = e }
        return s
    }

    static func integer(_ description: String) -> JSONObject {
        ["type": "integer", "description": description]
    }

    static func number(_ description: String) -> JSONObject {
        ["type": "number", "description": description]
    }

    static func boolean(_ description: String) -> JSONObject {
        ["type": "boolean", "description": description]
    }

    static func array(_ description: String, items: JSONObject) -> JSONObject {
        ["type": "array", "description": description, "items": items]
    }

    /// A free-form object (used for recurrence / alarm sub-objects that we
    /// document in the description rather than exhaustively in schema).
    static func freeObject(_ description: String) -> JSONObject {
        ["type": "object", "description": description]
    }
}
