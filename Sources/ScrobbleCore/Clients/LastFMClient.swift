import Foundation

public struct LastFMSession: Sendable, Equatable {
    public let username: String
    public let key: String

    public init(username: String, key: String) {
        self.username = username
        self.key = key
    }
}

/// What Last.fm reported for one `track.scrobble` batch.
public struct LastFMScrobbleResult: Sendable, Equatable {
    public let accepted: Int
    public let ignored: Int
    /// One entry per scrobble, in the order Last.fm lists them: 0 when
    /// accepted, otherwise Last.fm's ignored-message code (for example 3 =
    /// timestamp too old, 5 = daily scrobble limit exceeded).
    public let ignoredCodes: [Int]

    public init(accepted: Int, ignored: Int, ignoredCodes: [Int]) {
        self.accepted = accepted
        self.ignored = ignored
        self.ignoredCodes = ignoredCodes
    }
}

public enum LastFMError: Error, Equatable {
    /// Error 9: the session key is no longer valid. The user must log in again.
    case invalidSession
    /// Error 10: Last.fm doesn't accept this API key. Retrying won't help;
    /// scrobbling to Last.fm should stop.
    case invalidAPIKey
    /// Error 11: Last.fm is offline. Try again later.
    case serviceOffline
    /// Error 13: the signature doesn't match. Usually the shared secret
    /// isn't the one that belongs to the API key, and every signed request
    /// fails the same way, so scrobbling to Last.fm should stop. A play whose
    /// text Last.fm signs differently gets it too, so the queue checks the
    /// key with `getToken` before stopping.
    case invalidSignature
    /// Error 16: a temporary error on Last.fm's side. Try again later.
    case temporaryError
    /// Error 29: rate limit exceeded.
    case rateLimitExceeded
    /// Error 26: Last.fm suspended this API key (the client is banned).
    /// Retrying won't help; scrobbling to Last.fm should stop.
    case apiKeySuspended
    /// Error 33: since December 1, 2026 this method needs the account that
    /// owns the API key to have Last.fm Pro. Logging in and scrobbling don't
    /// (Last.fm's update of November 26, 2026); loving a track and reading
    /// profile data do.
    case proRequired
    /// Any other Last.fm error code.
    case api(code: Int, message: String)
    /// A non-2xx response with no Last.fm error body.
    case httpStatus(Int)
    /// A 2xx response whose body didn't have the expected shape.
    case unexpectedResponse
    /// `track.scrobble` takes 1 to 50 scrobbles per request.
    case invalidBatchSize(Int)

    /// True for the errors that mean Last.fm won't take the request again
    /// with this API key and shared secret (10, 13, 26, and 33 should a
    /// scrobble ever get it), so sending to Last.fm should stop.
    public var rejectsAPIKey: Bool {
        self == .invalidAPIKey || self == .apiKeySuspended || self == .invalidSignature || self == .proRequired
    }

    /// Last.fm's error number, when the error came from Last.fm.
    public var code: Int? {
        switch self {
        case .invalidSession: 9
        case .invalidAPIKey: 10
        case .serviceOffline: 11
        case .invalidSignature: 13
        case .temporaryError: 16
        case .apiKeySuspended: 26
        case .rateLimitExceeded: 29
        case .proRequired: 33
        case .api(let code, _): code
        case .httpStatus, .unexpectedResponse, .invalidBatchSize: nil
        }
    }

    init(code: Int, message: String) {
        switch code {
        case 9: self = .invalidSession
        case 10: self = .invalidAPIKey
        case 11: self = .serviceOffline
        case 13: self = .invalidSignature
        case 16: self = .temporaryError
        case 26: self = .apiKeySuspended
        case 29: self = .rateLimitExceeded
        case 33: self = .proRequired
        default: self = .api(code: code, message: message)
        }
    }
}

extension LastFMError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidSession:
            "Your Last.fm login has expired. Log in again."
        case .invalidAPIKey:
            "Last.fm doesn't accept this API key. Check you copied the key, not the shared secret."
        case .invalidSignature:
            "The shared secret doesn't match this API key. Copy both again from Last.fm."
        case .serviceOffline:
            "Last.fm is offline right now. Try again in a few minutes."
        case .temporaryError:
            "Last.fm had a temporary problem. Try again in a moment."
        case .rateLimitExceeded:
            "Last.fm is limiting requests right now. Try again in a few minutes."
        case .apiKeySuspended:
            "Last.fm has suspended this API key."
        case .proRequired:
            "This needs Last.fm Pro on the API key's account. Scrobbling still works."
        case .api(_, let message):
            ConnectionMessage.plainServerMessage(message) ?? "Last.fm couldn't do that. Try again later."
        case .httpStatus(429):
            "Last.fm is limiting requests right now. Try again in a few minutes."
        case .httpStatus(let status) where (400..<500).contains(status):
            "Last.fm refused the request."
        case .httpStatus:
            "Last.fm isn't answering right now. Try again later."
        case .unexpectedResponse:
            "Last.fm sent an answer ScrobbleKit couldn't read."
        case .invalidBatchSize:
            "ScrobbleKit made a mistake sending to Last.fm. Try again."
        }
    }
}

/// Last.fm API 2.0 client. Every call is a signed, form-urlencoded POST with
/// `format=json`.
public struct LastFMClient: Sendable {
    public static let endpoint = URL(string: "https://ws.audioscrobbler.com/2.0/")!
    public static let maxBatchSize = 50

    /// Not secret: it travels in every request. Identifies which key a
    /// session or an error belongs to.
    public let apiKey: String
    private let sharedSecret: String
    private let transport: any HTTPTransport

    public init(apiKey: String, sharedSecret: String, transport: any HTTPTransport = URLSession.shared) {
        self.apiKey = apiKey
        self.sharedSecret = sharedSecret
        self.transport = transport
    }

    /// `auth.getToken`: a signed request that only succeeds when Last.fm
    /// accepts both the API key and its shared secret, so it checks a key
    /// pair before anyone logs in with it.
    public func getToken() async throws -> String {
        let data = try await call("auth.getToken", [:], sessionKey: nil)
        guard let response = try? JSONDecoder().decode(TokenResponse.self, from: data), !response.token.isEmpty else {
            throw LastFMError.unexpectedResponse
        }
        return response.token
    }

    /// Exchanges the token from the web login callback for a session key.
    public func getSession(token: String) async throws -> LastFMSession {
        let data = try await call("auth.getSession", ["token": token], sessionKey: nil)
        guard let response = try? JSONDecoder().decode(SessionResponse.self, from: data) else {
            throw LastFMError.unexpectedResponse
        }
        return LastFMSession(username: response.session.name, key: response.session.key)
    }

    /// Ignores `track.listenedAt`. Succeeds on any 2xx response without a
    /// Last.fm error body; the response content isn't checked.
    public func updateNowPlaying(_ track: Scrobble, sessionKey: String) async throws {
        var parameters = ["artist": track.artist, "track": track.track]
        parameters.addIfPresent("album", track.album)
        parameters.addIfPresent("albumArtist", track.albumArtist)
        parameters.addIfPresent("duration", track.durationSec.map(String.init))
        parameters.addIfPresent("mbid", track.recordingMBID)
        _ = try await call("track.updateNowPlaying", parameters, sessionKey: sessionKey)
    }

    /// Submits 1 to 50 scrobbles in one request. Timestamps are sent as whole
    /// Unix seconds (UTC).
    public func scrobble(_ scrobbles: [Scrobble], sessionKey: String) async throws -> LastFMScrobbleResult {
        guard (1...Self.maxBatchSize).contains(scrobbles.count) else {
            throw LastFMError.invalidBatchSize(scrobbles.count)
        }

        var parameters: [String: String] = [:]
        for (index, scrobble) in scrobbles.enumerated() {
            parameters["artist[\(index)]"] = scrobble.artist
            parameters["track[\(index)]"] = scrobble.track
            parameters["timestamp[\(index)]"] = String(Int(scrobble.listenedAt.timeIntervalSince1970))
            parameters.addIfPresent("album[\(index)]", scrobble.album)
            parameters.addIfPresent("albumArtist[\(index)]", scrobble.albumArtist)
            parameters.addIfPresent("duration[\(index)]", scrobble.durationSec.map(String.init))
            parameters.addIfPresent("mbid[\(index)]", scrobble.recordingMBID)
        }

        let data = try await call("track.scrobble", parameters, sessionKey: sessionKey)
        guard let response = try? JSONDecoder().decode(ScrobbleResponse.self, from: data) else {
            throw LastFMError.unexpectedResponse
        }
        let body = response.scrobbles
        return LastFMScrobbleResult(
            accepted: body.attr.accepted.value,
            ignored: body.attr.ignored.value,
            ignoredCodes: body.scrobble.values.map(\.ignoredMessage.code.value)
        )
    }

    /// `track.love`: marks the track as loved on the user's Last.fm profile.
    public func love(artist: String, track: String, sessionKey: String) async throws {
        _ = try await call("track.love", ["artist": artist, "track": track], sessionKey: sessionKey)
    }

    /// Adds method, api_key, sk (if given), api_sig and format, sends the
    /// request, and returns the body of a successful response.
    private func call(_ method: String, _ parameters: [String: String], sessionKey: String?) async throws -> Data {
        var parameters = parameters
        parameters["method"] = method
        parameters["api_key"] = apiKey
        if let sessionKey { parameters["sk"] = sessionKey }
        parameters["api_sig"] = Signature.lastFM(parameters, secret: sharedSecret)
        parameters["format"] = "json"

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.formEncode(parameters).utf8)

        let (data, response) = try await transport.send(request)
        // Last.fm sends error bodies with 4xx/5xx and sometimes with 200.
        if let error = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
            throw LastFMError(code: error.error.value, message: error.message ?? "")
        }
        guard (200..<300).contains(response.statusCode) else {
            throw LastFMError.httpStatus(response.statusCode)
        }
        return data
    }

    static func formEncode(_ parameters: [String: String]) -> String {
        parameters
            .sorted { $0.key < $1.key }
            .map { "\($0.key.percentEncodedUnreserved)=\($0.value.percentEncodedUnreserved)" }
            .joined(separator: "&")
    }
}

private extension Dictionary where Key == String, Value == String {
    /// Leaves out nil and empty values instead of sending empty fields.
    mutating func addIfPresent(_ key: String, _ value: String?) {
        if let value, !value.isEmpty { self[key] = value }
    }
}

// MARK: - Response bodies

private struct ErrorResponse: Decodable {
    let error: LenientInt
    let message: String?
}

private struct TokenResponse: Decodable {
    let token: String
}

private struct SessionResponse: Decodable {
    struct Session: Decodable {
        let name: String
        let key: String
    }

    let session: Session
}

private struct ScrobbleResponse: Decodable {
    struct Body: Decodable {
        struct Attr: Decodable {
            let accepted: LenientInt
            let ignored: LenientInt
        }

        struct Item: Decodable {
            struct IgnoredMessage: Decodable {
                let code: LenientInt
            }

            let ignoredMessage: IgnoredMessage
        }

        let attr: Attr
        let scrobble: OneOrMany<Item>

        enum CodingKeys: String, CodingKey {
            case attr = "@attr"
            case scrobble
        }
    }

    let scrobbles: Body
}

/// Last.fm's JSON sends some integers as strings ("0").
private struct LenientInt: Decodable {
    let value: Int

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let int = try? container.decode(Int.self) {
            value = int
        } else if let int = Int(try container.decode(String.self)) {
            value = int
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an integer")
        }
    }
}

/// Last.fm's JSON sends a lone object where a one-element array is expected.
private struct OneOrMany<Element: Decodable>: Decodable {
    let values: [Element]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let many = try? container.decode([Element].self) {
            values = many
        } else {
            values = [try container.decode(Element.self)]
        }
    }
}
