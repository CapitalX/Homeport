import Foundation
@testable import Homeport

/// Decode JSON inside the untrusted envelope in fixture responses.
func testPayload(_ text: String) -> JSONObject? {
    guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return nil }
    return (try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8))) as? JSONObject
}
