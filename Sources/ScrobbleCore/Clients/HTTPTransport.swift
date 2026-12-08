import Foundation

/// Sends one HTTP request. The API clients take this instead of URLSession so
/// tests can reply with canned responses and no network.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: HTTPTransport {
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }
}

extension String {
    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    /// Percent-encodes everything except RFC 3986 unreserved characters, so
    /// `&`, `=`, `+` and spaces in track names can't break a form body or
    /// query string.
    ///
    /// Encodes the UTF-8 bytes by hand. Foundation's `addingPercentEncoding`
    /// returns nil for a title bridged from the music library that holds half
    /// of a UTF-16 surrogate pair; `utf8` turns that half into U+FFFD instead.
    var percentEncodedUnreserved: String {
        var encoded: [UInt8] = []
        encoded.reserveCapacity(utf8.count)
        for byte in utf8 {
            if Self.isUnreserved(byte) {
                encoded.append(byte)
            } else {
                encoded += [UInt8(ascii: "%"), Self.hexDigits[Int(byte >> 4)], Self.hexDigits[Int(byte & 0x0F)]]
            }
        }
        return String(decoding: encoded, as: UTF8.self)
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
            true
        default:
            false
        }
    }
}
