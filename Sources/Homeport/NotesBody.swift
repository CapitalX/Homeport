import Foundation
import zlib

/// Notes stores gzip-compressed protobuf: document(2) → note(3) → text(2).
/// Formatting/attachments are deliberately left to Notes.app for HTML reads.
enum NotesBody {
    enum DecodeFailure: String, Error, CustomStringConvertible {
        case compression = "invalid/oversized gzip or zlib stream (32 MiB limit)"
        case document = "invalid protobuf document field 2"
        case note = "invalid protobuf note field 3"
        case text = "invalid protobuf text field 2"
        case encoding = "invalid UTF-8 text"
        case attachment = "embedded object requires Notes.app"
        var description: String { rawValue }
    }

    static func decode(_ data: Data) -> String? { try? decodeChecked(data) }

    /// The note's own text with embedded objects dropped. Search only:
    /// table and attachment contents are not in it, so reads still use Notes.app.
    static func decodeIgnoringAttachments(_ data: Data) -> String? {
        try? decodeChecked(data, allowAttachments: true).replacingOccurrences(of: "\u{FFFC}", with: "")
    }

    static func decodeChecked(_ data: Data, allowAttachments: Bool = false) throws -> String {
        guard let protobuf = inflate(data) else { throw DecodeFailure.compression }
        guard let document = field(2, in: protobuf) else { throw DecodeFailure.document }
        guard let note = field(3, in: document) else { throw DecodeFailure.note }
        guard let text = field(2, in: note) else { throw DecodeFailure.text }
        guard let string = String(data: text, encoding: .utf8) else { throw DecodeFailure.encoding }
        guard allowAttachments || !string.contains("\u{FFFC}") else { throw DecodeFailure.attachment }
        return string
    }

    private static func inflate(_ data: Data) -> Data? {
        // Bound both compressed input and expanded output; malformed library
        // data must not exhaust the daemon's memory or monopolise its queue.
        let maximum = 32 * 1024 * 1024
        guard !data.isEmpty, data.count <= maximum else { return nil }
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        return data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            var output = Data()
            var chunk = [UInt8](repeating: 0, count: 16384)
            while true {
                let status = chunk.withUnsafeMutableBufferPointer { buffer -> Int32 in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                let count = chunk.count - Int(stream.avail_out)
                guard output.count <= maximum - count else { return nil }
                output.append(contentsOf: chunk.prefix(count))
                if status == Z_STREAM_END { return stream.avail_in == 0 ? output : nil }
                guard status == Z_OK, count > 0 else { return nil }
            }
        }
    }

    /// Read one length-delimited protobuf field, validating the entire message
    /// and skipping unknown fields. Reject truncated/overflowing varints.
    static func field(_ wanted: UInt64, in data: Data) -> Data? {
        let bytes = [UInt8](data)
        var index = 0
        func varint() -> UInt64? {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard index < bytes.count else { return nil }
                let byte = bytes[index]; index += 1
                if shift == 63 && byte > 1 { return nil }
                result |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return result }
            }
            return nil
        }
        var found: Data?
        while index < bytes.count {
            guard let tag = varint(), tag >> 3 > 0 else { return nil }
            if tag >> 3 == wanted && tag & 7 != 2 { return nil }
            let size: Int
            switch tag & 7 {
            case 0:
                guard varint() != nil else { return nil }
                continue
            case 1: size = 8
            case 2:
                guard let length = varint(), length <= UInt64(bytes.count - index) else { return nil }
                size = Int(length)
            case 5: size = 4
            default: return nil
            }
            guard size <= bytes.count - index else { return nil }
            if tag >> 3 == wanted {
                guard tag & 7 == 2, found == nil else { return nil }
                found = Data(bytes[index..<(index + size)])
            }
            index += size
        }
        return found
    }
}
