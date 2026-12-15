import Foundation
import Security

/// One short, plain sentence for a failed connect, login or check, for the
/// place where the user tried it. No status codes: they mean nothing to
/// someone who wanted to log in.
public enum ConnectionMessage {
    public static func text(for error: Error, service: String) -> String {
        switch error {
        case let error as URLError: urlError(error, service: service)
        case let error as LastFMError: lastfm(error)
        case let error as ListenBrainzError: listenbrainz(error)
        case let error as KeychainError: keychain(error)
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
        default: "Last.fm didn't take that. Try again."
        }
    }

    private static func listenbrainz(_ error: ListenBrainzError) -> String {
        switch error {
        case .invalidToken: "ListenBrainz didn't accept that token. Copy it again from listenbrainz.org/settings."
        case .rateLimited: "ListenBrainz is busy. Try again in a minute."
        case .httpStatus: "ListenBrainz isn't answering. Try again later."
        default: "ListenBrainz didn't take that. Try again."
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

    /// The error's own words when they're short; a plain line otherwise.
    private static func fallback(_ error: Error, service: String) -> String {
        let described = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return described.count <= 90 ? described : "Something went wrong with \(service). Try again."
    }
}
