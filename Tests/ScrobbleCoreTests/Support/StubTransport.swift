import Foundation
@testable import ScrobbleCore

/// Records requests and replies with queued canned responses, in order.
/// State is guarded by a lock because some tests send concurrently.
final class StubTransport: HTTPTransport, @unchecked Sendable {
    struct Response {
        var status: Int
        var body: Data
        var headers: [String: String] = [:]
        /// Thrown instead of answering, like a request that never got a response.
        var error: (any Error)?

        static func json(_ body: String, status: Int = 200, headers: [String: String] = [:]) -> Response {
            Response(status: status, body: Data(body.utf8), headers: headers)
        }

        /// The request fails without a response: offline, or cancelled.
        static func failure(_ error: any Error) -> Response {
            Response(status: 0, body: Data(), error: error)
        }
    }

    private let lock = NSLock()
    private var queued: [Response]
    private var recorded: [URLRequest] = []

    var requests: [URLRequest] { lock.withLock { recorded } }

    init(_ responses: Response...) {
        queued = responses
    }

    init(_ responses: [Response]) {
        queued = responses
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let next: Response? = lock.withLock {
            recorded.append(request)
            return queued.isEmpty ? nil : queued.removeFirst()
        }
        guard let response = next else { throw URLError(.resourceUnavailable) }
        if let error = response.error { throw error }
        let http = HTTPURLResponse(
            url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers
        )!
        return (response.body, http)
    }
}

extension URLRequest {
    /// The body parsed as a JSON object, for comparing against an expected dictionary.
    var jsonBody: NSDictionary? {
        guard let body = httpBody else { return nil }
        return try? JSONSerialization.jsonObject(with: body) as? NSDictionary
    }
}

extension URLRequest {
    /// The body decoded as application/x-www-form-urlencoded.
    var formParameters: [String: String] {
        guard let body = httpBody, let string = String(data: body, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for pair in string.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ part: Substring) -> String {
                part.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            }
            result[decode(parts[0])] = parts.count > 1 ? decode(parts[1]) : ""
        }
        return result
    }
}

/// Answers by URL: the first route whose fragment the URL contains. For code
/// that sends several requests at once, in no fixed order.
final class RoutedTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let routes: [(fragment: String, response: StubTransport.Response)]
    private var recorded: [URLRequest] = []

    var requests: [URLRequest] { lock.withLock { recorded } }

    init(_ routes: [(String, StubTransport.Response)]) {
        self.routes = routes.map { (fragment: $0.0, response: $0.1) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recorded.append(request) }
        let url = request.url!.absoluteString
        guard let response = routes.first(where: { url.contains($0.fragment) })?.response else {
            throw URLError(.resourceUnavailable)
        }
        let http = HTTPURLResponse(
            url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers
        )!
        return (response.body, http)
    }
}
