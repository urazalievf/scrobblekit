import Foundation

/// One sentence for a failed connect, login or check, for the place where
/// the user tried it.
public enum ConnectionMessage {
    public static func text(for error: Error, service: String) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                return "You're offline. Connect to the internet and try again."
            case .timedOut:
                return "\(service) took too long to answer. Try again."
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "Couldn't reach \(service). Check your connection, or try again later."
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
                return "Couldn't open a secure connection to \(service). A VPN, proxy or captive Wi-Fi page can cause this."
            case .cancelled:
                return "Cancelled."
            default:
                return "Couldn't reach \(service) (\(urlError.code.rawValue)). Try again."
            }
        }
        if let described = (error as? LocalizedError)?.errorDescription {
            return described
        }
        return error.localizedDescription
    }
}
