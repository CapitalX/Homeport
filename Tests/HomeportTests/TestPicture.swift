import CoreGraphics
import ImageIO
import XCTest

/// An encoded picture, drawn here so no real one is ever in the repo: blue on the left, clear on the right.
func testPicture(_ width: Int = 64, _ height: Int = 40, type: String = "public.png",
                 properties: [CFString: Any] = [:]) throws -> Data {
    let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    let data = NSMutableData()
    let out = try XCTUnwrap(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
    CGImageDestinationAddImage(out, try XCTUnwrap(context.makeImage()), properties as CFDictionary)
    XCTAssertTrue(CGImageDestinationFinalize(out))
    return data as Data
}
