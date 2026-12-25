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
        throw ToolError("The picture could not be encoded under \(limit / 1000) KB.")
    }

    /// The bundle identifier of the app a caller means by `wanted` (its name or its
    /// identifier), among the apps with a window on screen. A `hidden` app is refused
    /// here, by identifier, so a localized or misspelled name cannot get past it, and
    /// is not in the list of what is open either.
    static func bundle(for wanted: String, among open: [(name: String, bundle: String)], hidden: Set<String>) throws -> String {
        guard let app = open.first(where: { $0.bundle.caseInsensitiveCompare(wanted) == .orderedSame
                                            || $0.name.localizedCaseInsensitiveCompare(wanted) == .orderedSame }) else {
            let names = Set(open.filter { !hidden.contains($0.bundle) }.map(\.name)).sorted()
            throw ToolError("\(wanted) has no window on screen.",
                            hint: names.isEmpty ? nil : "Open now: " + names.joined(separator: ", ") + ".")
        }
        guard !hidden.contains(app.bundle) else {
            throw ToolError("\(app.name) is withheld by the owner's policy, so there is no screenshot of it.")
        }
        return app.bundle
    }

    /// The frontmost window of one app and nothing else: not what is behind it, beside it or in front of it.
    private static func grab(app wanted: String, hidden: Set<String>) async throws -> (image: CGImage, app: String, windows: Int) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        // Layer 0 is ordinary windows; menus, panels and overlays sit above it, and some apps keep tiny helper windows.
        let windows = content.windows.filter { $0.windowLayer == 0 && $0.frame.width >= 40 && $0.frame.height >= 40 }
        let open = windows.compactMap { window in
            window.owningApplication.map { (name: $0.applicationName, bundle: $0.bundleIdentifier) }
        }
        let target = try bundle(for: wanted, among: open, hidden: hidden)
        let own = windows.filter { $0.owningApplication?.bundleIdentifier == target }
        // ScreenCaptureKit does not promise an order; the window server's list is front to back.
        let order = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [JSONObject] ?? [])
            .compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        guard let window = order.lazy.compactMap({ id in own.first { $0.windowID == id } }).first ?? own.first else {
            throw ToolError("\(wanted) has no window on screen.")
        }
        let configuration = SCStreamConfiguration()
        configuration.ignoreShadowsSingleWindow = true
        let image = try await capture(SCContentFilter(desktopIndependentWindow: window), configuration)
        return (image, window.owningApplication?.applicationName ?? wanted, own.count)
    }

    /// One still of what `filter` lets through, at most `maxSide` long.
    private static func capture(_ filter: SCContentFilter, _ configuration: SCStreamConfiguration) async throws -> CGImage {
        let scale = Double(filter.pointPixelScale)
        let size = fit(width: Double(filter.contentRect.width) * scale, height: Double(filter.contentRect.height) * scale)
        configuration.width = size.width
        configuration.height = size.height
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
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
        return (try await capture(filter, SCStreamConfiguration()), index + 1, displays.count)
    }

    private static func blocking<T>(_ grab: @escaping () async throws -> T) throws -> T {
        try MapsTools.waitFor("The screenshot", hint: "The Mac may be asleep or logged out.") { finish in
            Task {
                do { finish(.success(try await grab())) }
                catch { finish(.failure(error)) }
            }
        }
    }

    private static let captureTool = Tool(
        name: "screen_capture",
        description: """
        Take a screenshot of this Mac's screen and return it as an image you can look at, with its \
        `width`, `height`, `display` and the number of `displays`. The main display unless `display` \
        says otherwise. Prefer `app` when one app is what matters: it returns that app's frontmost \
        window, even if something covers it, and nothing else on the screen, with `app` and how many \
        `windows` it has open. Use it to see what is open or to check how something looks; for the \
        content of messages, notes, events or files the dedicated tools are cheaper and complete. Apps \
        the owner's policy withholds are left out of the picture and listed under `leftOut`. Needs the \
        Screen Recording permission on the Mac. Call it directly: a batch or job returns only the text.
        """,
        inputSchema: Schema.object([
            "app": Schema.string("Only this app's frontmost window: its name (Safari) or bundle identifier. It must be open on screen"),
            "display": Schema.integer("Which display, from 1 to `displays` (default: the main one); not together with `app`")
        ]),
        handler: { args in
            let app = args.string("app").flatMap { $0.isEmpty ? nil : $0 }
            guard app == nil || args["display"] == nil else {
                throw ToolError("Pass `app` or `display`, not both: an app's window is captured wherever it is.")
            }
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
            if let app {
                let shot = try blocking { try await grab(app: app, hidden: hidden) }
                return ImageResult(json: ["width": shot.image.width, "height": shot.image.height,
                                          "app": shot.app, "windows": shot.windows],
                                   image: try jpeg(shot.image), mimeType: "image/jpeg")
            }
            let number = args.int("display")
            let shot = try blocking { try await grab(display: number, hidden: hidden) }
            return ImageResult(json: ["width": shot.image.width, "height": shot.image.height,
                                      "display": shot.display, "displays": shot.displays,
                                      "leftOut": hidden.sorted()],
                               image: try jpeg(shot.image), mimeType: "image/jpeg")
        }
    )
}
