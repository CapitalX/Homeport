import CoreGraphics
import Foundation
import ImageIO

/// A picture file as something a model can look at: the first frame, upright,
/// at most `ScreenTools.maxSide` pixels long, re-encoded as JPEG. Only pixels
/// are carried over, so the original's metadata (where a photo was taken, with
/// which device) never leaves the Mac. Nothing is written to disk.
enum Pictures {
    /// A small file can claim enormous dimensions; decoding one would take the memory it asks for.
    static let maxPixels = 100_000_000

    /// The picture at `url`, with its size added to `json`. nil when ImageIO cannot read the file as one.
    /// The caller has already decided that `url` may be read.
    static func result(of url: URL, json: JSONObject, maxPixels: Int = maxPixels) throws -> ImageResult? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue else { return nil }
        guard width * height <= Double(maxPixels) else {
            throw ToolError("\(url.lastPathComponent) is \(Int(width)) x \(Int(height)) pixels, which is too large to open.")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // a phone photo stored on its side comes out upright
            kCGImageSourceThumbnailMaxPixelSize: min(ScreenTools.maxSide, Int(max(width, height)))
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
              let opaque = onWhite(image) else { return nil }
        var json = json
        json["width"] = opaque.width
        json["height"] = opaque.height
        return ImageResult(json: json, image: try ScreenTools.jpeg(opaque), mimeType: "image/jpeg")
    }

    /// JPEG has no transparency, and dark text on a clear background would vanish into black.
    private static func onWhite(_ image: CGImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let whole = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(whole)
        context.draw(image, in: whole)
        return context.makeImage()
    }
}
