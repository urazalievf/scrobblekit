import Foundation
import Security

/// One short, plain sentence for a failed connect, login, check or send,
/// for the place where the user tried it (`text`), or for a send the queue
/// retries by itself (`sendText`). No status codes: they mean nothing to
/// someone who wanted to log in.
///
/// Every case of the app's own errors has its own line: the switches have no
/// `default`, so a new case doesn't compile until it says something.
public enum ConnectionMessage {
    /// `service` names the service the screen was talking to; it's used only
    /// for network errors, which don't say which service they came from.
    public static func text(for error: Error, service: String) -> String {
        switch error {
        case let error as URLError: urlError(error, service: service)
        case let error as LastFMError: lastfm(error)
        case let error as ListenBrainzError: listenbrainz(error)
        case let error as KeychainError: keychain(error)
        // Its own words come from an exhaustive switch where it's defined.
        case let error as LastFMKeyError: error.errorDescription ?? fallback(error, service: service)
        default: fallback(error, service: service)
        }
    }

    /// A service's own message, when it reads as one short plain line: up to
    /// 90 characters and no digits. Nil otherwise, so a code, a timestamp or
    /// a long explanation never reaches a person.
    static func plainServerMessage(_ message: String) -> String? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 90,
              trimmed.range(of: #"\d"#, options: .regularExpression) == nil else { return nil }
        return trimmed
    }

    /// The line for a send the queue makes by itself (a play's row, a
    /// service's status). After an error that isn't the play's fault
    /// (`RetryPolicy.isTransient`) the queue sends again on its own, so the
    /// line says what happens next instead of asking the user to try again.
    /// Anything else reads as `text` does.
    public static func sendText(for error: Error, service: String) -> String {
        switch error {
        case let error as URLError: sendURLError(error, service: service)
        case let error as LastFMError: sendLastFM(error)
        case let error as ListenBrainzError: sendListenBrainz(error)
        default: text(for: error, service: service)
        }
    }

    private static func sendURLError(_ error: URLError, service: String) -> String {
        guard RetryPolicy.isTransient(error) else { return urlError(error, service: service) }
        return switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            "You're offline. Plays are saved and send when you're back online."
        case .timedOut:
            "\(service) took too long to answer. ScrobbleKit will try again."
        // A Wi-Fi login page: something only the user can do.
        case .secureConnectionFailed:
            urlError(error, service: service)
        default:
            "Couldn't reach \(service). ScrobbleKit will try again."
        }
    }

    private static func sendLastFM(_ error: LastFMError) -> String {
        switch error {
        case .serviceOffline: "Last.fm isn't answering. ScrobbleKit will try again."
        case .temporaryError, .api(code: 8, _), .unexpectedResponse:
            "Last.fm had a temporary problem. ScrobbleKit will try again."
        case .rateLimitExceeded, .httpStatus(429): "Last.fm is busy. ScrobbleKit will try again."
        case .httpStatus(let status) where (500..<600).contains(status):
            "Last.fm isn't answering. ScrobbleKit will try again."
        case .invalidSession, .invalidAPIKey, .invalidSignature, .apiKeySuspended, .proRequired, .api, .httpStatus,
             .invalidBatchSize:
            lastfm(error)
        }
    }

    private static func sendListenBrainz(_ error: ListenBrainzError) -> String {
        switch error {
        case .rateLimited: "ListenBrainz is busy. ScrobbleKit will try again."
        case .httpStatus(let status) where (500..<600).contains(status):
            "ListenBrainz isn't answering. ScrobbleKit will try again."
        case .unexpectedResponse: "ListenBrainz had a temporary problem. ScrobbleKit will try again."
        case .invalidToken, .badRequest, .httpStatus, .invalidListenCount:
            listenbrainz(error)
        }
    }

    private static func urlError(_ error: URLError, service: String) -> String {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            "You're offline. Connect to the internet and try again."
        case .timedOut:
            "\(service) took too long to answer. Try again."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
            "Couldn't connect securely to \(service). Check your VPN or Wi-Fi login."
        case .cancelled:
            "Cancelled."
        default:
            "Couldn't reach \(service). Try again later."
        }
    }

    private static func lastfm(_ error: LastFMError) -> String {
        switch error {
        case .invalidSession: "Your Last.fm login expired. Log in again."
        case .invalidAPIKey: "Last.fm doesn't accept this API key. Check you copied the key, not the secret."
        case .invalidSignature: "The shared secret doesn't match this key. Copy both again."
        case .httpStatus(429): "Last.fm is busy. Try again in a few minutes."
        // A status like 404 is an answer: Last.fm is up and turned this down.
        case .httpStatus(let status) where (400..<500).contains(status): "Last.fm refused this request."
        case .serviceOffline, .httpStatus: "Last.fm isn't answering. Try again later."
        case .temporaryError: "Last.fm had a temporary problem. Try again."
        case .rateLimitExceeded: "Last.fm is busy. Try again in a few minutes."
        case .apiKeySuspended: "Last.fm suspended this API key. Use another one."
        case .proRequired: "This needs Last.fm Pro on the key's account. Scrobbling still works."
        case .api(code: 4, _): "Last.fm turned down the login. Log in again."
        case .api(code: 8, _): "Last.fm couldn't do that just now. Try again later."
        case .api(code: 14, _): "Allow access on Last.fm, then try again."
        case .api(code: 15, _): "The Last.fm login timed out. Log in again."
        case .api: "Last.fm refused this request."
        case .unexpectedResponse: "Last.fm sent an answer ScrobbleKit couldn't read. Try again later."
        case .invalidBatchSize: "ScrobbleKit made a mistake sending to Last.fm. Try again."
        }
    }

    private static func listenbrainz(_ error: ListenBrainzError) -> String {
        switch error {
        case .invalidToken: "ListenBrainz didn't accept that token. Copy it again from listenbrainz.org/settings."
        case .rateLimited: "ListenBrainz is busy. Try again in a minute."
        case .badRequest: "ListenBrainz refused this request."
        case .httpStatus(let status) where (400..<500).contains(status): "ListenBrainz refused this request."
        case .httpStatus: "ListenBrainz isn't answering. Try again later."
        case .unexpectedResponse: "ListenBrainz sent an answer ScrobbleKit couldn't read. Try again later."
        case .invalidListenCount: "ScrobbleKit made a mistake sending to ListenBrainz. Try again."
        }
    }

    private static func keychain(_ error: KeychainError) -> String {
        switch error {
        case .unexpectedStatus(errSecMissingEntitlement): "This build can't use the Keychain. Install the signed app."
        case .unexpectedStatus(errSecInteractionNotAllowed): "The Keychain is locked. Unlock your device and try again."
        case .unexpectedStatus: "The Keychain wouldn't save this. Try again."
        case .invalidData: "A saved login couldn't be read. Connect again."
        }
    }

    /// Errors from outside the app (a login sheet, the system): their own
    /// words when they read as one plain line (`plainServerMessage`: short,
    /// no codes). Otherwise a plain line of the app's own.
    private static func fallback(_ error: Error, service: String) -> String {
        let described = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return plainServerMessage(described) ?? "Something went wrong with \(service). Try again."
    }
}
