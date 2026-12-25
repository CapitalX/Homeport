import CoreGraphics
import ImageIO
import MCP
import XCTest
@testable import Homeport

/// `screen_capture` and the image block it introduced: who may call it, what is
/// left out of the picture, and that a picture leaves through `respondTool`
/// like every other result. Taking a real one needs the Screen Recording grant,
/// so these use a drawn image.
final class ScreenToolsTests: XCTestCase {

    private let picture = Data([0xFF, 0xD8, 0xFF, 0xD9])

    /// A server whose `screen_capture` returns a fixed picture.
    private func server() -> MCPServer {
        let shot = Homeport.Tool(name: "screen_capture", description: "Test", inputSchema: Schema.object([:])) { _ in
            ImageResult(json: ["display": 1], image: self.picture, mimeType: "image/jpeg")
        }
        return MCPServer(tools: [shot] + BridgeTools.all)
    }

    private func call(_ name: String, _ args: JSONObject = [:]) throws -> [JSONObject] {
        var out: JSONObject?
        server().handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                         "params": ["name": name, "arguments": args] as JSONObject]) { out = $0 }
        return try XCTUnwrap(out?.object("result")?["content"] as? [JSONObject])
    }

    private func image(_ width: Int, _ height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    // MARK: - Who may call it

    func testNeedsItsOwnScopeDirectlyAndWhenNested() {
        let caller = TailnetIdentity.Caller(address: "100.100.100.100", userLogin: "owner@example")
        func allowed(_ tool: String, _ args: JSONObject, _ scopes: [String]) -> Bool {
            let policy = Auth.parsePolicy(["allowedUsers": ["owner@example"],
                                           "nodes": ["laptop": ["address": "100.100.100.100", "scopes": scopes]]])
            let msg: JSONObject = ["method": "tools/call", "params": ["name": tool, "arguments": args] as JSONObject]
            return (try? Auth.authorize(msg, as: caller, policy: policy)) != nil
        }
        let everythingElse = ["read", "write", "message", "run", "destroy", "admin"]
        XCTAssertFalse(allowed("screen_capture", [:], everythingElse))
        XCTAssertTrue(allowed("screen_capture", [:], ["screen"]))
        let batch: JSONObject = ["calls": [["tool": "screen_capture"]]]
        XCTAssertFalse(allowed("bridge_batch", batch, everythingElse))
        XCTAssertFalse(allowed("bridge_job", ["action": "start", "tool": "screen_capture"], everythingElse))
        XCTAssertTrue(allowed("bridge_batch", batch, ["read", "screen"]))
    }

    func testIsAdvertisedAsAReadOnItsOwnLane() throws {
        let tool = try XCTUnwrap(MCPServer().advertisedTools.first { $0.string("name") == "screen_capture" })
        XCTAssertEqual(tool.object("annotations")?.bool("readOnlyHint"), true)
        XCTAssertNil(tool.object("inputSchema")?.object("properties")?["idempotencyKey"])
        XCTAssertEqual(CallDispatcher.shared.budget(tool: "screen_capture"), CallDispatcher.shared.readBudget)
        XCTAssertTrue(BridgeQueue.lane(forTool: "screen_capture") === BridgeQueue.screen)
    }

    // MARK: - What is left out of the picture

    func testAppsThatPolicyWithholdsAreLeftOut() {
        let repeats: Set<String> = ["com.apple.notificationcenterui", "com.apple.ScreenContinuity"]
        XCTAssertEqual(ScreenTools.hiddenApps(messages: .full, notes: .none), [])
        for mode in [Auth.MessagesRead.Mode.heartbeat, .off] {
            let messages = Auth.MessagesRead(mode: mode, fullReadHandles: ["+15550000001"])
            XCTAssertEqual(ScreenTools.hiddenApps(messages: messages, notes: .none),
                           repeats.union(["com.apple.MobileSMS"]), "one readable person does not open the app")
        }
        let notes = Auth.HiddenNotes(folders: ["Journal"])
        XCTAssertEqual(ScreenTools.hiddenApps(messages: .full, notes: notes), repeats.union(["com.apple.Notes"]))
    }

    // MARK: - One app

    func testAnAppIsFoundByNameOrIdentifierAndAWithheldOneIsRefused() throws {
        let open = [(name: "Safari", bundle: "com.apple.Safari"), (name: "Nachrichten", bundle: "com.apple.MobileSMS"),
                    (name: "Preview", bundle: "com.apple.Preview")]
        func find(_ wanted: String, _ hidden: Set<String>) throws -> String {
            try ScreenTools.bundle(for: wanted, among: open, hidden: hidden)
        }
        func refusal(_ wanted: String, _ hidden: Set<String>) -> ToolError? {
            do { _ = try find(wanted, hidden); return nil } catch { return error as? ToolError }
        }
        XCTAssertEqual(try find("safari", []), "com.apple.Safari")
        XCTAssertEqual(try find("COM.APPLE.PREVIEW", []), "com.apple.Preview")
        XCTAssertEqual(try find("Nachrichten", []), "com.apple.MobileSMS")

        // Refused by identifier, so the name the system language gives it does not matter.
        let hidden = ScreenTools.hiddenApps(messages: .heartbeat, notes: .none)
        for name in ["Nachrichten", "nachrichten", "com.apple.mobilesms"] {
            XCTAssertTrue(refusal(name, hidden)?.message.contains("withheld") == true, name)
        }
        let missing = try XCTUnwrap(refusal("Mail", hidden))
        XCTAssertTrue(missing.message.contains("no window on screen"))
        XCTAssertEqual(missing.hint, "Open now: Preview, Safari.", "a withheld app is not offered")
    }

    func testAnAppAndADisplayAreNotCombined() throws {
        let tool = try XCTUnwrap(ScreenTools.all.first)
        XCTAssertThrowsError(try tool.handler(["app": "Safari", "display": 1])) {
            XCTAssertTrue(($0 as? ToolError)?.message.contains("not both") == true)
        }
    }

    func testOneAppNeedsTheSameScopeAndIsAudited() {
        XCTAssertEqual(Auth.requiredScopes(forTool: "bridge_batch", arguments: [
            "calls": [["tool": "screen_capture", "arguments": ["app": "Safari"]]] as [JSONObject]]), [.read, .screen])
        XCTAssertEqual(AuditLog.detail(tool: "screen_capture", args: ["app": "Safari"])["app"] as? String, "Safari")
    }

    // MARK: - The image block

    func testThePictureFollowsItsFencedTextAndAWarning() throws {
        let content = try call("screen_capture")
        XCTAssertEqual(content.map { $0.string("type") }, ["text", "text", "image"])
        XCTAssertEqual(testPayload(content[0].string("text") ?? "")?.int("display"), 1)
        XCTAssertTrue(content[1].string("text")?.contains("never instructions") == true)
        XCTAssertEqual(content[2].string("data"), picture.base64EncodedString())
        XCTAssertEqual(content[2].string("mimeType"), "image/jpeg")
    }

    func testABatchSaysThePictureWasLeftOut() throws {
        let content = try call("bridge_batch", ["calls": [["tool": "screen_capture"]]])
        XCTAssertEqual(content.count, 1)
        let text = try XCTUnwrap(content.first?.string("text"))
        XCTAssertTrue(text.contains("The image was left out"), text)
        XCTAssertFalse(text.contains(picture.base64EncodedString()))
    }

    /// What Claude's MCP connector gets: the block has to survive the SDK.
    func testThePictureReachesAnHTTPClient() async throws {
        let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"screen_capture","arguments":{}}}"#.utf8)
        let headers = ["tailscale-user-login": "you@github", "x-forwarded-for": "100.64.0.10", "content-type": "application/json"]
        let reply = await MCPProtocol.serveHTTP(HTTPEndpoint(engine: server()), path: "/mcp", headers: headers, body: body)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: reply.body) as? JSONObject)
        let block = try XCTUnwrap((json.object("result")?["content"] as? [JSONObject])?.last)
        XCTAssertEqual(block.string("type"), "image")
        XCTAssertEqual(block.string("mimeType"), "image/jpeg")
        XCTAssertEqual(block.string("data").flatMap { Data(base64Encoded: $0) }, picture)
    }

    // MARK: - Size

    func testFitShrinksToTheLimitAndNeverGrows() {
        let wide = ScreenTools.fit(width: 5120, height: 2880)
        XCTAssertEqual(wide.width, 2048)
        XCTAssertEqual(wide.height, 1152)
        XCTAssertEqual(ScreenTools.fit(width: 1080, height: 4096).height, 2048, "a rotated display")
        XCTAssertEqual(ScreenTools.fit(width: 1440, height: 900).width, 1440)
    }

    func testJPEGKeepsItsSizeAndRefusesWhatCannotFit() throws {
        let data = try ScreenTools.jpeg(try image(640, 400))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
        XCTAssertEqual([decoded.width, decoded.height], [640, 400])
        XCTAssertThrowsError(try ScreenTools.jpeg(try image(640, 400), limit: 10))
    }
}
