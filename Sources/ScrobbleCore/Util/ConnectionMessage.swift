import Foundation
import Security

/// One short, plain sentence for a failed connect, login, check or send,
/// for the place where the user tried it. No status codes: they mean nothing
/// to someone who wanted to log in.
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
    /// words when they're short; a plain line otherwise.
    private static func fallback(_ error: Error, service: String) -> String {
        let described = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return described.count <= 90 ? described : "Something went wrong with \(service). Try again."
    }
}
