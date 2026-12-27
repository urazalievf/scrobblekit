import XCTest
@testable import ScrobbleCore

/// The words the screens show: one short line each, in plain language.
final class ScreenCopyTests: XCTestCase {
    /// The longest line a status, notice or error may be.
    private let limit = 90

    private func assertShort(_ text: String, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(text.count, limit, "\(what) is \(text.count) characters: \(text)", file: file, line: line)
        XCTAssertFalse(text.isEmpty, "\(what) is empty", file: file, line: line)
        XCTAssertFalse(text.contains("!"), "\(what) shouts: \(text)", file: file, line: line)
    }

    private var everyError: [Error] {
        let urlCodes: [URLError.Code] = [
            .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff,
            .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
            .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
            .cancelled, .badServerResponse, .unknown, .resourceUnavailable,
        ]
        let lastfm: [LastFMError] = [
            .invalidSession, .invalidAPIKey, .serviceOffline, .invalidSignature, .temporaryError,
            .rateLimitExceeded, .apiKeySuspended, .proRequired,
            .api(code: 14, message: "Unauthorized Token - This token has not been authorized by the user, so try again"),
            .api(code: 4, message: ""), .api(code: 6, message: ""), .api(code: 8, message: "Operation failed"),
            .api(code: 15, message: ""), .api(code: 99, message: String(repeating: "Something long. ", count: 8)),
            .httpStatus(404), .httpStatus(500), .httpStatus(503), .unexpectedResponse, .invalidBatchSize(51),
        ]
        let listenbrainz: [ListenBrainzError] = [
            .invalidToken, .rateLimited(retryAfter: 30), .rateLimited(retryAfter: nil),
            .badRequest(message: String(repeating: "A listen's track_metadata is missing a field. ", count: 4)),
            .badRequest(message: ""), .httpStatus(404), .httpStatus(500), .httpStatus(503),
            .unexpectedResponse, .invalidListenCount(.single, 2),
        ]
        let keychain: [KeychainError] = [
            .unexpectedStatus(-34018), .unexpectedStatus(-25308), .unexpectedStatus(-25299), .invalidData,
        ]
        let key: [LastFMKeyError] = [.missingAPIKey, .missingSharedSecret, .noAPIKey, .noTokenInCallback, .keyChangedDuringLogin]
        let other = NSError(domain: "com.apple.AuthenticationServices.WebAuthenticationSession", code: 2, userInfo: [
            NSLocalizedDescriptionKey: String(repeating: "The operation couldn't be completed because of a long reason. ", count: 3),
        ])
        // Appended one list at a time: one long `+` chain of differently typed
        // arrays is more than the Swift 6.1 compiler will type-check.
        var errors: [Error] = urlCodes.map { URLError($0) }
        errors.append(contentsOf: lastfm as [Error])
        errors.append(contentsOf: listenbrainz as [Error])
        errors.append(contentsOf: keychain as [Error])
        errors.append(contentsOf: key as [Error])
        errors.append(other)
        return errors
    }

    func testNoLongCopy() {
        for text in [AccountCopy.lastfmKeyWhere, AccountCopy.lastfmKeyPrivacy, AccountCopy.lastfmNoKey,
                     AccountCopy.listenbrainzTokenPrivacy, AccountCopy.lastfmAPIAccountsLink,
                     AccountCopy.lastfmCreateKeyLink, AccountCopy.lastfmFindKeyLink, AccountCopy.lastfmUseListenBrainz] {
            assertShort(text, "AccountCopy")
        }
        for kind in ServiceKind.allCases {
            assertShort(kind.tagline, "\(kind.name) tagline")
        }
        // What connecting needs, not a slogan.
        XCTAssertEqual(ServiceKind.listenbrainz.tagline, "Free, with a MusicBrainz account.")
        XCTAssertEqual(ServiceKind.lastfm.tagline, "Needs a Last.fm account.")

        for text in [MusicAccessCopy.notAllowedYet, MusicAccessCopy.off, MusicAccessCopy.restricted] {
            assertShort(text, "MusicAccessCopy")
            // The state, not the button's words.
            XCTAssertFalse(text.hasPrefix("Allow"), text)
        }

        for code in [10, 13, 26, 33, 99] {
            assertShort(RejectedKeyCopy.title(code), "RejectedKeyCopy.title(\(code))")
            for listenbrainz in [true, false] {
                assertShort(RejectedKeyCopy.message(code, listenbrainzConnected: listenbrainz),
                            "RejectedKeyCopy.message(\(code), \(listenbrainz))")
            }
        }

        let states: [ServiceState] = [
            .unknown, .ok, .notConnected, .needsLogin, .keyRejected(code: 13), .keyRejected(code: 26),
            .failing(String(repeating: "ListenBrainz rejected the listen: a very long reason from the server. ", count: 3)),
        ]
        for lastfm in states {
            for listenbrainz in states {
                for (lastfmConnected, listenbrainzConnected) in [(true, true), (true, false), (false, true), (false, false)] {
                    for (pending, failed) in [(0, 0), (1, 0), (12_345, 0), (0, 1), (12_345, 12_345)] {
                        let summary = StatusSummary.make(
                            status: QueueStatus(lastfm: lastfm, listenbrainz: listenbrainz, lastFlush: nil),
                            lastfmConnected: lastfmConnected, listenbrainzConnected: listenbrainzConnected,
                            pending: pending, failed: failed
                        )
                        assertShort(summary.headline, "StatusSummary headline")
                    }
                }
            }
            assertShort(AccountStatus.lastFM(user: "a-rather-long-user-name", hasKey: true, state: lastfm).text, "AccountStatus")
            assertShort(AccountStatus.listenBrainz(user: "a-rather-long-user-name", state: lastfm).text, "AccountStatus")
        }

        for service in ["ListenBrainz", "Last.fm"] {
            for error in everyError {
                assertShort(ConnectionMessage.text(for: error, service: service), "ConnectionMessage for \(error)")
            }
        }
    }

    func testConnectionMessagesArePlain() {
        let statuses: [Error] = [404, 500, 503].flatMap { [ListenBrainzError.httpStatus($0), LastFMError.httpStatus($0)] as [Error] }
        for error in statuses {
            let service = error is LastFMError ? "Last.fm" : "ListenBrainz"
            let text = ConnectionMessage.text(for: error, service: service)
            XCTAssertFalse(text.contains("HTTP"), text)
            XCTAssertNil(text.range(of: #"\d{3}"#, options: .regularExpression), "shows a status code: \(text)")
            XCTAssertTrue(text.contains(service), "says which service: \(text)")
        }
        XCTAssertEqual(ConnectionMessage.text(for: ListenBrainzError.httpStatus(503), service: "ListenBrainz"),
                       "ListenBrainz isn't answering. Try again later.")
        // A 404 is an answer, not silence.
        XCTAssertEqual(ConnectionMessage.text(for: ListenBrainzError.httpStatus(404), service: "ListenBrainz"),
                       "ListenBrainz refused this request.")
        XCTAssertEqual(ConnectionMessage.text(for: LastFMError.httpStatus(404), service: "Last.fm"),
                       "Last.fm refused this request.")
        XCTAssertEqual(ConnectionMessage.text(for: LastFMError.httpStatus(429), service: "Last.fm"),
                       "Last.fm is busy. Try again in a few minutes.")

        // A system error's own words reach the screen only without a code in them.
        struct SystemError: LocalizedError { var errorDescription: String? }
        XCTAssertEqual(ConnectionMessage.text(for: SystemError(errorDescription: "The login window closed."), service: "Last.fm"),
                       "The login window closed.")
        XCTAssertEqual(ConnectionMessage.text(for: SystemError(errorDescription: "The operation failed (code 1)."),
                                              service: "Last.fm"),
                       "Something went wrong with Last.fm. Try again.")

        let offline = ConnectionMessage.text(for: URLError(.notConnectedToInternet), service: "ListenBrainz")
        XCTAssertTrue(offline.hasPrefix("You're offline."), offline)
        XCTAssertNil(offline.range(of: #"\d"#, options: .regularExpression), offline)

        // Neither raw error text nor codes reach the status line.
        let retrying = StatusSummary.make(
            status: QueueStatus(lastfm: .ok, listenbrainz: .failing("ListenBrainz HTTP 503"), lastFlush: nil),
            lastfmConnected: true, listenbrainzConnected: true, pending: 3, failed: 0
        )
        XCTAssertEqual(retrying.headline, "Retrying ListenBrainz")
        XCTAssertEqual(retrying.level, .attention)
    }

    func testEveryErrorSaysWhatHappened() {
        func text(_ error: Error, _ service: String) -> String { ConnectionMessage.text(for: error, service: service) }

        for service in ["ListenBrainz", "Last.fm"] {
            for error in everyError {
                let said = text(error, service)
                XCTAssertFalse(said.contains("didn't take that"), "vague for \(error): \(said)")
                let known = error is URLError || error is LastFMError || error is ListenBrainzError
                    || error is KeychainError || error is LastFMKeyError
                if known {
                    XCTAssertFalse(said.contains("Something went wrong"), "falls back for \(error): \(said)")
                }
            }
        }

        XCTAssertEqual(text(LastFMError.unexpectedResponse, "Last.fm"),
                       "Last.fm sent an answer ScrobbleKit couldn't read. Try again later.")
        XCTAssertEqual(text(ListenBrainzError.unexpectedResponse, "ListenBrainz"),
                       "ListenBrainz sent an answer ScrobbleKit couldn't read. Try again later.")
        XCTAssertEqual(text(LastFMError.api(code: 14, message: "Unauthorized Token"), "Last.fm"),
                       "Allow access on Last.fm, then try again.")
        XCTAssertEqual(text(ListenBrainzError.badRequest(message: "track_metadata missing"), "ListenBrainz"),
                       "ListenBrainz refused this request.")
        XCTAssertEqual(text(ListenBrainzError.badRequest(message: ""), "ListenBrainz"),
                       "ListenBrainz refused this request.")

        // A mistake inside the app is said as one, never as the user's.
        for (error, service) in [(LastFMError.invalidBatchSize(51) as Error, "Last.fm"),
                                 (ListenBrainzError.invalidListenCount(.single, 2) as Error, "ListenBrainz")] {
            let said = text(error, service)
            XCTAssertTrue(said.contains("ScrobbleKit"), said)
            XCTAssertTrue(said.contains(service), said)
            XCTAssertNil(said.range(of: #"\b(you|your)\b"#, options: [.regularExpression, .caseInsensitive]), said)
        }

        // The same words whichever screen asks.
        XCTAssertEqual(text(LastFMError.unexpectedResponse, "ListenBrainz"), text(LastFMError.unexpectedResponse, "Last.fm"))
    }

    func testRefusedKeyIsSaidWithoutCodes() {
        XCTAssertEqual(AccountStatus.lastFM(user: "u", hasKey: true, state: .keyRejected(code: 10)).text, "Key refused")
        XCTAssertFalse(RejectedKeyCopy.message(10).contains("error"), RejectedKeyCopy.message(10))
        XCTAssertTrue(RejectedKeyCopy.message(10, listenbrainzConnected: true).contains("ListenBrainz"))
        XCTAssertFalse(RejectedKeyCopy.message(10, listenbrainzConnected: false).contains("ListenBrainz"))
        XCTAssertEqual(RejectedKeyCopy.message(33, listenbrainzConnected: false),
                       "Scrobbling doesn't need Pro. Check again later. Plays wait here.")
    }
}
