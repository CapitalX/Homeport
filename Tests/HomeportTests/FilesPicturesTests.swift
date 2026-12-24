import CoreGraphics
import CoreText
import ImageIO
import XCTest
@testable import Homeport

/// `files_read` on pictures: what comes back, that the folder limits and the
/// Messages and Notes policies hold on this path too, and that batches and jobs
/// stay inside the same limits.
final class FilesPicturesTests: XCTestCase {

    private var home: URL!
    private var documents: URL { home.appendingPathComponent("Documents") }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("pictures-\(UUID().uuidString)")
        try write(try testPicture(), "Documents/diagram.png")
        try write(try testPicture(), "Secrets/private.png")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func write(_ data: Data, _ path: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func policy(roots: [String] = ["~/Documents"], messages: String = "full", hidden: [String] = []) -> Auth.Policy {
        Auth.parsePolicy(["filesRoots": roots, "messagesRead": ["mode": messages], "hiddenNoteFolders": hidden])
    }

    private func read(_ path: String, _ policy: Auth.Policy? = nil) throws -> Any {
        try FilesTools.read(["path": path], policy: policy ?? self.policy(), home: home)
    }

    private func message(_ body: () throws -> Any) -> String {
        do { let value = try body(); return "no error: \(value)" } catch { return (error as? ToolError)?.message ?? "\(error)" }
    }

    // MARK: - What comes back

    func testAPictureComesBackAsAnUprightJPEGWithoutItsMetadata() throws {
        // Stored on its side (orientation 6), with a location, as a phone does.
        try write(try testPicture(3000, 1500, type: "public.jpeg", properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.5, kCGImagePropertyGPSLatitudeRef: "N"] as [CFString: Any]
        ]), "Documents/photo.jpg")
        let photo = try XCTUnwrap(try read("~/Documents/photo.jpg") as? ImageResult)
        XCTAssertEqual(photo.mimeType, "image/jpeg")
        XCTAssertEqual([photo.json.int("width"), photo.json.int("height")], [1024, 2048])
        XCTAssertEqual(photo.json.string("name"), "photo.jpg")

        let source = try XCTUnwrap(CGImageSourceCreateWithData(photo.image as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary], "where a photo was taken stays on the Mac")
    }

    func testAClearBackgroundTurnsWhiteAndASmallPictureKeepsItsSize() throws {
        let picture = try XCTUnwrap(try read("~/Documents/diagram.png") as? ImageResult)
        XCTAssertEqual([picture.json.int("width"), picture.json.int("height")], [64, 40])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(picture.image as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 256,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 40))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let clear = 20 * 256 + 60 * 4
        XCTAssertGreaterThan(pixels[clear], 240)
        XCTAssertGreaterThan(pixels[clear + 1], 240)
    }

    func testTextStaysTextAndOtherBinariesAreStillRefused() throws {
        try write(Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8), "Documents/logo.svg")
        try write(Data([1, 0, 2, 0, 3]), "Documents/blob.bin")
        try write(Data([1, 0, 2, 0, 3]), "Documents/fake.png")
        XCTAssertEqual((try read("~/Documents/logo.svg") as? JSONObject)?.string("text")?.hasPrefix("<svg"), true)
        for name in ["blob.bin", "fake.png"] {
            XCTAssertTrue(message { try read("~/Documents/\(name)") }.contains("not a text file or a picture"), name)
        }
    }

    // MARK: - What it must not reach

    func testAPictureOutsideTheRootsIsRefusedHoweverItIsReached() throws {
        try FileManager.default.createSymbolicLink(at: documents.appendingPathComponent("link.png"),
                                                   withDestinationURL: home.appendingPathComponent("Secrets/private.png"))
        for path in ["~/Secrets/private.png", "~/Documents/../Secrets/private.png", "~/Documents/link.png"] {
            XCTAssertTrue(message { try read(path) }.contains("outside the configured file roots"), path)
        }
        XCTAssertTrue(message { try read("~/Documents/diagram.png", policy(roots: [])) }.contains("No file roots"))
    }

    func testAWideRootIsNoWayAroundTheMessagesOrNotesPolicy() throws {
        let attachment = "Library/Messages/Attachments/ab/photo.png"
        let note = "Library/Group Containers/notes/Media/scan.png"
        let cloud = "Library/Mobile Documents/Docs/chart.png"
        for path in [attachment, note, cloud] { try write(try testPicture(), path) }

        for closed in [policy(roots: ["~"], messages: "heartbeat"), policy(roots: ["~"], messages: "off"),
                       policy(roots: ["~"], hidden: ["Journal"])] {
            for path in [attachment, note] {
                XCTAssertTrue(message { try read("~/" + path, closed) }.contains("policy withholds"), path)
            }
            XCTAssertTrue(try read("~/" + cloud, closed) is ImageResult, "iCloud Drive holds ordinary files")
            XCTAssertTrue(try read("~/Documents/diagram.png", closed) is ImageResult)
        }
        XCTAssertTrue(try read("~/" + attachment, policy(roots: ["~"])) is ImageResult, "nothing is withheld")

        // The same folder spelled another way, where the disk ignores case.
        let respelled = "~/library/messages/attachments/ab/photo.png"
        if FileManager.default.fileExists(atPath: home.appendingPathComponent("library").path) {
            XCTAssertTrue(message { try read(respelled, policy(roots: ["~"], messages: "heartbeat")) }.contains("policy withholds"))
        }
    }

    /// Texted files of every kind, reached by reading, listing or a Spotlight hit.
    func testFilesPeopleTextedFollowTheMessagesSetting() throws {
        let texted = "Library/Messages/Attachments/ab/plan.txt"
        try write(Data("meet at noon".utf8), texted)
        try write(Data("a log".utf8), "Library/Logs/app.log")
        try FileManager.default.createSymbolicLink(at: documents.appendingPathComponent("texts"),
                                                   withDestinationURL: home.appendingPathComponent("Library/Messages"))
        let roots = FilesPolicy.roots(from: ["~"], home: home)
        let enrolled = Auth.parsePolicy(["filesRoots": ["~"], "messagesRead": ["mode": "heartbeat", "fullReadHandles": ["+15550000001"]] as JSONObject])
        for closed in [policy(roots: ["~"], messages: "heartbeat"), enrolled, policy(roots: ["~"], messages: "off")] {
            // files_list, files_read and a search's `path` all resolve through here.
            for path in ["~/" + texted, "~/Library/Messages", "~/Library/Messages/Attachments", "~/Documents/texts/Attachments"] {
                XCTAssertTrue(message { try FilesPolicy.resolve(path, roots: roots, home: home, policy: closed) }
                    .contains("belongs to Messages"), path)
            }
            XCTAssertFalse(FilesPolicy.mayShow(home.appendingPathComponent(texted), roots: roots, policy: closed, home: home))
            XCTAssertTrue(FilesPolicy.mayShow(home.appendingPathComponent("Library/Logs/app.log"), roots: roots, policy: closed, home: home))
        }
        // A root that names the folder itself is no way in either.
        XCTAssertTrue(message { try read("~/" + texted, policy(roots: ["~/Library/Messages"], messages: "heartbeat")) }.contains("belongs to Messages"))
        XCTAssertEqual((try read("~/Library/Logs/app.log", policy(roots: ["~"], messages: "heartbeat")) as? JSONObject)?.string("text"), "a log")
        XCTAssertEqual((try read("~/" + texted, policy(roots: ["~"])) as? JSONObject)?.string("text"), "meet at noon")
        XCTAssertTrue(FilesPolicy.mayShow(home.appendingPathComponent(texted), roots: roots, policy: policy(roots: ["~"]), home: home))
    }

    /// Files attached to notes sit in the Notes store, whatever folder the note is in.
    func testFilesInNotesFollowTheHiddenFolders() throws {
        let attached = "Library/Group Containers/group.com.apple.notes/Accounts/A1/Media/B2/1_C3/plan.pdf"
        let page = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: page))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: nil, nil))
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 72, y: 72)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "secret plan")), context)
        context.endPDFPage()
        context.closePDF()
        try write(page as Data, attached)

        let open = try XCTUnwrap(try read("~/" + attached, policy(roots: ["~"])) as? JSONObject)
        XCTAssertTrue(open.string("text")?.contains("secret plan") == true, "nothing is hidden: \(open)")
        let refusal = message { try read("~/" + attached, policy(roots: ["~"], hidden: ["Journal"])) }
        XCTAssertTrue(refusal.contains("belongs to Notes"), refusal)

        // Listing it, a Spotlight hit and Notes' other container are closed the same way.
        let roots = FilesPolicy.roots(from: ["~"], home: home)
        let hidden = policy(roots: ["~"], hidden: ["Journal"])
        let cached = "Library/Containers/com.apple.Notes/Data/tmp/plan.txt"
        try write(Data("secret plan".utf8), cached)
        for path in ["~/Library/Group Containers/group.com.apple.notes/Accounts", "~/" + cached] {
            XCTAssertTrue(message { try FilesPolicy.resolve(path, roots: roots, home: home, policy: hidden) }.contains("belongs to Notes"), path)
        }
        XCTAssertFalse(FilesPolicy.mayShow(home.appendingPathComponent(attached), roots: roots, policy: hidden, home: home))
        XCTAssertTrue(FilesPolicy.mayShow(home.appendingPathComponent(attached), roots: roots, policy: policy(roots: ["~"]), home: home))
        XCTAssertTrue(try read("~/Documents/diagram.png", hidden) is ImageResult, "other files stay open")
    }

    func testAnEnormousPictureIsNotDecoded() throws {
        let url = documents.appendingPathComponent("diagram.png")
        XCTAssertNoThrow(try Pictures.result(of: url, json: [:], maxPixels: 64 * 40))
        let refusal = message { try Pictures.result(of: url, json: [:], maxPixels: 64 * 40 - 1) as Any }
        XCTAssertTrue(refusal.contains("64 x 40 pixels, which is too large"), refusal)
    }

    // MARK: - Batches, jobs and scopes

    private func call(_ name: String, _ args: JSONObject) throws -> [JSONObject] {
        let (policy, home) = (self.policy(), try XCTUnwrap(self.home))
        let tool = Tool(name: "files_read", description: "Test", inputSchema: Schema.object(["path": Schema.string("")])) {
            try FilesTools.read($0, policy: policy, home: home)
        }
        var out: JSONObject?
        MCPServer(tools: [tool] + BridgeTools.all).handle(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": args] as JSONObject]) { out = $0 }
        return try XCTUnwrap(out?.object("result")?["content"] as? [JSONObject])
    }

    func testDirectCallsShowThePictureWhileBatchesAndJobsKeepTheLimits() throws {
        let direct = try call("files_read", ["path": "~/Documents/diagram.png"])
        XCTAssertEqual(direct.map { $0.string("type") }, ["text", "text", "image"], "text, the warning, the picture")

        let batch = try call("bridge_batch", ["calls": [
            ["tool": "files_read", "arguments": ["path": "~/Documents/diagram.png"]],
            ["tool": "files_read", "arguments": ["path": "~/Secrets/private.png"]]] as [JSONObject]])
        XCTAssertEqual(batch.count, 1, "no image block")
        let results = try XCTUnwrap(testPayload(batch[0].string("text") ?? "")?["results"] as? [JSONObject])
        XCTAssertTrue(results[0].string("result")?.contains("The image was left out") == true)
        XCTAssertEqual(results[1].bool("isError"), true)
        XCTAssertTrue(results[1].string("result")?.contains("outside the configured file roots") == true)

        let started = testPayload(try call("bridge_job", ["action": "start", "tool": "files_read",
                                                          "arguments": ["path": "~/Documents/diagram.png"]])[0].string("text") ?? "")
        let id = try XCTUnwrap(started?.string("jobId"))
        let job = try call("bridge_job", ["action": "result", "jobId": id, "waitSeconds": 10])
        XCTAssertEqual(job.count, 1, "no image block")
        XCTAssertTrue(job[0].string("text")?.contains("The image was left out") == true, "\(job)")
    }
}
