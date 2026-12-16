import XCTest
@testable import ScrobbleCore

/// Errors and notices outside the screens' own copy: what a row says about a
/// send, why Last.fm didn't count a play, what Siri and a failing Shortcuts
/// action say. One short, plain line each.
final class ErrorCopyTests: XCTestCase {
    private let limit = 90

    private func assertPlain(_ text: String, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.isEmpty, "\(what) is empty", file: file, line: line)
        XCTAssertLessThanOrEqual(text.count, limit, "\(what) is \(text.count) characters: \(text)", file: file, line: line)
        XCTAssertFalse(text.contains("HTTP"), "\(what) says HTTP: \(text)", file: file, line: line)
        XCTAssertNil(text.range(of: #"\d"#, options: .regularExpression), "\(what) shows a code: \(text)", file: file, line: line)
        XCTAssertFalse(text.contains("!"), "\(what) shouts: \(text)", file: file, line: line)
    }

    func testListenBrainzUnreachableNote() {
        assertPlain(RecentPlaysSync.listenbrainzUnreachableNote, "the note while ListenBrainz can't be read")
    }

    // MARK: Why Last.fm didn't count a play

    // Each of Last.fm's reasons in its own plain line, without saying
    // "ignored" twice or showing a code; one Last.fm doesn't document gets a
    // plain line too.
    func testEveryLastFMIgnoredReasonIsPlain() {
        let record = ScrobbleRecord(Scrobble(artist: "A", track: "B", listenedAt: Date()), source: .poll)
        var reasons: [String] = []
        for code in [1, 2, 3, 4, 5, 9, 0, -1] {
            record.lastfmIgnored = code
            let reason = record.lastfmIgnoredReason ?? ""
            assertPlain(reason, "the reason for Last.fm's code \(code)")
            XCTAssertLessThanOrEqual(reason.components(separatedBy: "ignored").count, 2, "says ignored twice: \(reason)")
            reasons.append(reason)
        }
        XCTAssertEqual(Set(reasons.prefix(5)).count, 5, "one line per documented reason")
        XCTAssertEqual(reasons[5], "Last.fm didn't count it.")
    }

    // MARK: What a play's row and a service's status say about a send

    /// Errors a send can end with, of every kind the queue tells apart.
    private var sendErrors: [Error] {
        let url: [URLError.Code] = [
            .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .timedOut,
            .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .callIsActive, .secureConnectionFailed,
            .serverCertificateUntrusted, .cancelled, .badServerResponse, .unknown, .resourceUnavailable,
        ]
        let lastfm: [LastFMError] = [
            .invalidSession, .invalidAPIKey, .serviceOffline, .invalidSignature, .temporaryError, .rateLimitExceeded,
            .apiKeySuspended, .proRequired, .api(code: 6, message: ""), .api(code: 8, message: "Operation failed"),
            .api(code: 99, message: "Something"), .httpStatus(404), .httpStatus(429), .httpStatus(500),
            .httpStatus(503), .unexpectedResponse, .invalidBatchSize(51),
        ]
        let listenbrainz: [ListenBrainzError] = [
            .invalidToken, .rateLimited(retryAfter: 30), .rateLimited(retryAfter: nil), .badRequest(message: "x"),
            .httpStatus(404), .httpStatus(500), .httpStatus(503), .unexpectedResponse, .invalidListenCount(.single, 2),
        ]
        return url.map { URLError($0) } + lastfm + listenbrainz + [KeychainError.invalidData]
    }

    // The queue sends again by itself after an error that isn't the play's
    // fault, so the line says what happens next rather than asking the user
    // to try again. Other errors read as they do where the user acted.
    func testSendErrorsTheQueueRetriesSayWhatHappensNext() {
        XCTAssertEqual(ConnectionMessage.sendText(for: URLError(.notConnectedToInternet), service: "Last.fm"),
                       "You're offline. Plays are saved and send when you're back online.")
        XCTAssertEqual(ConnectionMessage.sendText(for: LastFMError.httpStatus(503), service: "Last.fm"),
                       "Last.fm isn't answering. ScrobbleKit will try again.")
        XCTAssertEqual(ConnectionMessage.sendText(for: ListenBrainzError.httpStatus(500), service: "ListenBrainz"),
                       "ListenBrainz isn't answering. ScrobbleKit will try again.")
        XCTAssertEqual(ConnectionMessage.sendText(for: LastFMError.rateLimitExceeded, service: "Last.fm"),
                       "Last.fm is busy. ScrobbleKit will try again.")

        for service in ["Last.fm", "ListenBrainz"] {
            for error in sendErrors {
                let said = ConnectionMessage.sendText(for: error, service: service)
                assertPlain(said, "sendText for \(error)")
                if RetryPolicy.isTransient(error) {
                    XCTAssertNil(said.range(of: "(?<!will )try again", options: [.regularExpression, .caseInsensitive]),
                                 "asks to try again after \(error): \(said)")
                } else {
                    XCTAssertEqual(said, ConnectionMessage.text(for: error, service: service), "\(error)")
                }
            }
        }
    }

    // What the user started themselves (a login, a key check) keeps asking
    // them to try again.
    func testAccountActionsKeepAskingToTryAgain() {
        XCTAssertEqual(ConnectionMessage.text(for: URLError(.notConnectedToInternet), service: "Last.fm"),
                       "You're offline. Connect to the internet and try again.")
        XCTAssertEqual(ConnectionMessage.text(for: LastFMError.httpStatus(503), service: "Last.fm"),
                       "Last.fm isn't answering. Try again later.")
    }
}
