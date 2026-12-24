import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// A picture beside a tool's JSON. The handler returns one of these and
/// `MCPServer.respondTool` turns it into the MCP image block, after the same
/// guards, audit line and envelope as any other result.
struct ImageResult {
    let json: JSONObject
    let image: Data
    let mimeType: String
}

/// A still of this Mac's screen, as an image the calling model can see.
///
/// A screen shows whatever is open, so three things stand in front of it: the
/// macOS Screen Recording grant (never requested by `--grant`; the owner adds
/// it by hand, and without it the tool is off on every transport), the
/// `screen` scope over HTTP (never implied by `read`), and `hiddenApps`, which
/// keeps this from being a way around the Messages and Notes policies.
/// Nothing is written to disk.
enum ScreenTools {
    static let all: [Tool] = [captureTool]

    /// Longest side sent, in pixels: text stays readable, and it is under the
    /// size at which Claude would shrink the picture itself.
    static let maxSide = 2048
    /// Base64 adds a third, and some MCP clients refuse a result over 1 MB.
    static let maxBytes = 750_000

    /// Apps left out of the picture because policy already withholds what they
    /// show: Messages unless its read mode is `full`, Notes while any folder is
    /// hidden, and with either one the two places that repeat them:
    /// Notification Center (banners and widgets) and iPhone Mirroring.
    static func hiddenApps(messages: Auth.MessagesRead, notes: Auth.HiddenNotes) -> Set<String> {
        var out = Set<String>()
        if messages.mode != .full { out.insert("com.apple.MobileSMS") }
        if !notes.folders.isEmpty { out.insert("com.apple.Notes") }
        if !out.isEmpty { out.formUnion(["com.apple.notificationcenterui", "com.apple.ScreenContinuity"]) }
        return out
    }

    /// `width` x `height` scaled down to fit `maxSide`; never scaled up.
    static func fit(width: Double, height: Double) -> (width: Int, height: Int) {
        let scale = min(1, Double(maxSide) / max(width, height, 1))
        return (max(1, Int((width * scale).rounded())), max(1, Int((height * scale).rounded())))
    }

    /// JPEG at the best quality that fits `limit` bytes.
    static func jpeg(_ image: CGImage, limit: Int = maxBytes) throws -> Data {
        for quality in [0.8, 0.6, 0.4, 0.2] {
            let data = NSMutableData()
            guard let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { break }
            CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(out) else { break }
            if data.length <= limit { return data as Data }
        }
        throw ToolError("The screenshot could not be encoded under \(limit / 1000) KB.")
    }

    /// One display (1-based; the main one when nil), without `hidden` apps.
    private static func grab(display number: Int?, hidden: Set<String>) async throws
        -> (image: CGImage, display: Int, displays: Int) {
        // Off-screen windows too, so an app about to show one is already on the list.
        // shortcut: an app launched between this list and the capture is not left out, revisit if captures get slow.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let displays = content.displays
        guard !displays.isEmpty else { throw ToolError("This Mac has no display to capture.") }
        let index = number.map { $0 - 1 } ?? displays.firstIndex { $0.displayID == CGMainDisplayID() } ?? 0
        guard displays.indices.contains(index) else {
            throw ToolError("There is no display \(index + 1); this Mac has \(displays.count).")
        }
        let filter = SCContentFilter(display: displays[index],
                                     excludingApplications: content.applications.filter { hidden.contains($0.bundleIdentifier) },
                                     exceptingWindows: [])
        let scale = Double(filter.pointPixelScale)
        let size = fit(width: Double(filter.contentRect.width) * scale, height: Double(filter.contentRect.height) * scale)
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return (image, index + 1, displays.count)
    }

    private static let captureTool = Tool(
        name: "screen_capture",
        description: """
        Take a screenshot of this Mac's screen and return it as an image you can look at, with its \
        `width`, `height`, `display` and the number of `displays`. The main display unless `display` \
        says otherwise. Use it to see what is open or to check how something looks; for the content \
        of messages, notes, events or files the dedicated tools are cheaper and complete. Apps the \
        owner's policy withholds are left out of the picture and listed under `leftOut`. Needs the \
        Screen Recording permission on the Mac. Call it directly: a batch or job returns only the text.
        """,
        inputSchema: Schema.object([
            "display": Schema.integer("Which display, from 1 to `displays` (default: the main one)")
        ]),
        handler: { args in
            // Asking for the main display first connects this windowless process to
            // the window server, which ScreenCaptureKit needs.
            _ = CGMainDisplayID()
            guard CGPreflightScreenCaptureAccess() else {
                throw ToolError("Screen Recording is not granted to Homeport, so there is no screenshot.",
                                hint: "On the Mac: System Settings > Privacy & Security > Screen & System Audio Recording, "
                                    + "add bin/Homeport.app, then restart the bridge.")
            }
            let policy = Auth.policy()
            let hidden = hiddenApps(messages: policy.messagesRead, notes: policy.hiddenNotes)
            let number = args.int("display")
            let shot: (image: CGImage, display: Int, displays: Int) = try MapsTools.waitFor(
                "The screenshot", hint: "The Mac may be asleep or logged out.") { finish in
                Task {
                    do { finish(.success(try await grab(display: number, hidden: hidden))) }
                    catch { finish(.failure(error)) }
                }
            }
            return ImageResult(json: ["width": shot.image.width, "height": shot.image.height,
                                      "display": shot.display, "displays": shot.displays,
                                      "leftOut": hidden.sorted()],
                               image: try jpeg(shot.image), mimeType: "image/jpeg")
        }
    )
}
