import Security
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

    // MARK: No codes in any error's own description

    // Shortcuts, alerts and rows show an error's description as it is: no
    // code, no "HTTP", no raw status. Last.fm's own plain message may stay.
    func testNoErrorTextShowsCodes() {
        var errors: [Error] = []
        let lastfm: [LastFMError] = [
            .invalidSession, .invalidAPIKey, .serviceOffline, .invalidSignature, .temporaryError, .rateLimitExceeded,
            .apiKeySuspended, .proRequired, .api(code: 6, message: ""), .api(code: 99, message: "Something went wrong"),
            .httpStatus(404), .httpStatus(503), .unexpectedResponse, .invalidBatchSize(51),
        ]
        let listenbrainz: [ListenBrainzError] = [
            .invalidToken, .rateLimited(retryAfter: 30), .badRequest(message: ""), .badRequest(message: "Bad listen"),
            .httpStatus(404), .httpStatus(503), .unexpectedResponse, .invalidListenCount(.single, 2),
        ]
        let keychain: [KeychainError] = [
            .unexpectedStatus(-25300), .unexpectedStatus(errSecMissingEntitlement),
            .unexpectedStatus(errSecInteractionNotAllowed), .invalidData,
        ]
        errors.append(contentsOf: lastfm as [Error])
        errors.append(contentsOf: listenbrainz as [Error])
        errors.append(contentsOf: keychain as [Error])
        // A server's message with a number in it, or a very long one, never reaches a person.
        let long = String(repeating: "Something went wrong. ", count: 10)
        errors.append(LastFMError.api(code: 6, message: "Invalid value 1700000000"))
        errors.append(LastFMError.api(code: 6, message: long))
        errors.append(ListenBrainzError.badRequest(message: "Invalid value 1700000000"))
        errors.append(ListenBrainzError.badRequest(message: long))
        for error in errors {
            let said = error.localizedDescription
            XCTAssertLessThanOrEqual(said.count, limit, "\(error) is too long: \(said)")
            XCTAssertFalse(said.contains("HTTP"), "\(error): \(said)")
            XCTAssertNil(said.range(of: #"\d"#, options: .regularExpression), "\(error) shows a number: \(said)")
            XCTAssertNil(said.range(of: "error", options: .caseInsensitive), "\(error) says error: \(said)")
        }
        XCTAssertEqual(LastFMError.httpStatus(503).localizedDescription, "Last.fm isn't answering right now. Try again later.")
        XCTAssertEqual(ListenBrainzError.httpStatus(503).localizedDescription, "ListenBrainz isn't answering right now. Try again later.")
        XCTAssertEqual(LastFMError.api(code: 6, message: "").localizedDescription, "Last.fm couldn't do that. Try again later.")
        XCTAssertEqual(LastFMError.api(code: 6, message: "Invalid parameters").localizedDescription, "Invalid parameters")
        XCTAssertEqual(LastFMError.api(code: 6, message: "Invalid value 1700000000").localizedDescription,
                       "Last.fm couldn't do that. Try again later.")
        XCTAssertEqual(ListenBrainzError.badRequest(message: "Invalid value 1700000000").localizedDescription,
                       "ListenBrainz refused the request.")
        // A 404 is an answer: the service is up and turned the request down.
        XCTAssertEqual(LastFMError.httpStatus(404).localizedDescription, "Last.fm refused the request.")
        XCTAssertEqual(ListenBrainzError.httpStatus(404).localizedDescription, "ListenBrainz refused the request.")
        XCTAssertEqual(LastFMError.httpStatus(429).localizedDescription,
                       "Last.fm is limiting requests right now. Try again in a few minutes.")
        // The server's own line is shown only when it fits with the prefix.
        let sixtyLetters = String(repeating: "a", count: 60)
        XCTAssertEqual(ListenBrainzError.badRequest(message: "Value for track_name is too long.").localizedDescription,
                       "ListenBrainz refused the request: Value for track_name is too long.")
        XCTAssertEqual(ListenBrainzError.badRequest(message: sixtyLetters).localizedDescription,
                       "ListenBrainz refused the request.")
        // A read or a delete can fail too, not only a save.
        XCTAssertEqual(KeychainError.unexpectedStatus(-25300).localizedDescription, "Couldn't use the Keychain. Try again.")
    }

    // MARK: What a failing Shortcuts action shows

    // Shortcuts shows an error's own description when an action fails.
    // These said what to do in up to 180 characters, one with a code.
    func testLongErrorDescriptionsAreShortAndPlain() {
        let errors: [Error] = [
            LastFMError.invalidAPIKey, LastFMError.invalidSignature, LastFMError.proRequired,
            ListenBrainzError.invalidToken, KeychainError.unexpectedStatus(errSecMissingEntitlement),
        ]
        for error in errors {
            assertPlain(error.localizedDescription, "\(error)'s description")
        }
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

    // MARK: What Siri says after Love This Song

    private enum LastFMLove: CaseIterable { case loved, needsPro, failed, notConnected }
    private enum ListenBrainzLove: CaseIterable { case loved, noMatch, failed, notConnected }

    private func love(_ track: String, by artist: String, lastfm: LastFMLove, listenbrainz: ListenBrainzLove) async -> String {
        let lastfmAnswer: StubTransport.Response = switch lastfm {
        case .loved, .notConnected: .json("{}")
        case .needsPro: .json(#"{"error":33,"message":"Pro Required"}"#, status: 403)
        case .failed: .failure(URLError(.notConnectedToInternet))
        }
        let listenbrainzAnswer: StubTransport.Response = listenbrainz == .failed
            ? .failure(URLError(.timedOut)) : .json(#"{"status":"ok"}"#)
        return await Love.send(
            Scrobble(artist: artist, track: track, listenedAt: Date()),
            recordingMBID: listenbrainz == .noMatch ? nil : "mbid",
            lastfm: LastFMClient(apiKey: "k", sharedSecret: "s", transport: StubTransport(lastfmAnswer)),
            lastfmSession: lastfm == .notConnected ? nil : "sk",
            listenbrainz: ListenBrainzClient(transport: StubTransport(listenbrainzAnswer)),
            listenbrainzToken: listenbrainz == .notConnected ? nil : "token"
        )
    }

    // Whatever happened, and however long the names, Siri's answer is one
    // short line: long names give way to the track alone, then to "it".
    func testLoveAnswersAreShortForLongNames() async {
        let names = [
            ("Words", "Low"),
            ("Variations on a Theme by Haydn for Orchestra, Including the Long Finale", "Low"),
            ("Variations on a Theme by Haydn for Orchestra, Including the Long Finale",
             "The Philharmonic Orchestra of a Very Long City Name and Its Chorus"),
        ]
        for (track, artist) in names {
            for lastfm in LastFMLove.allCases {
                for listenbrainz in ListenBrainzLove.allCases {
                    let said = await love(track, by: artist, lastfm: lastfm, listenbrainz: listenbrainz)
                    XCTAssertLessThanOrEqual(said.count, limit, "\(lastfm), \(listenbrainz): \(said.count): \(said)")
                    XCTAssertFalse(said.contains("Apple"), said)
                }
            }
        }
    }

    func testLoveAnswersNameTheSongWhenThereIsRoom() async {
        let both = await love("Words", by: "Low", lastfm: .loved, listenbrainz: .loved)
        XCTAssertEqual(both, "Loved Words by Low on Last.fm and ListenBrainz.")
        let pro = await love("Words", by: "Low", lastfm: .needsPro, listenbrainz: .loved)
        XCTAssertEqual(pro, "Loved Words by Low on ListenBrainz. Last.fm loves need a Pro key.")
        let neither = await love("Words", by: "Low", lastfm: .needsPro, listenbrainz: .noMatch)
        XCTAssertEqual(neither, "Couldn't love it. Last.fm loves need a Pro key and ListenBrainz needs a MusicBrainz match.")
        let long = "Variations on a Theme by Haydn for Orchestra, Including the Long Finale"
        let trackOnly = await love(long, by: "Low", lastfm: .loved, listenbrainz: .notConnected)
        XCTAssertEqual(trackOnly, "Loved \(long) on Last.fm.")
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
        // Appended one list at a time: a `+` chain of differently typed arrays
        // can be more than the Swift 6.1 compiler will type-check.
        var errors: [Error] = url.map { URLError($0) }
        errors.append(contentsOf: lastfm as [Error])
        errors.append(contentsOf: listenbrainz as [Error])
        errors.append(KeychainError.invalidData)
        return errors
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
