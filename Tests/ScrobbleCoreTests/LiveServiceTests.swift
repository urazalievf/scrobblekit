import XCTest
@testable import ScrobbleCore

/// Calls the real Last.fm and ListenBrainz servers with made-up credentials,
/// to catch an API change that canned responses can't. Skipped unless
/// `SCROBBLEKIT_LIVE_TESTS=1`:
///
///     SCROBBLEKIT_LIVE_TESTS=1 swift test --filter LiveServiceTests
final class LiveServiceTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SCROBBLEKIT_LIVE_TESTS"] == "1",
                          "set SCROBBLEKIT_LIVE_TESTS=1 to call the real services")
    }

    func testLastFMRefusesAnUnknownKeyWithError10() async {
        let client = LastFMClient(apiKey: "0123456789abcdef0123456789abcdef", sharedSecret: "fedcba9876543210fedcba9876543210")
        do {
            _ = try await client.getToken()
            XCTFail("Last.fm accepted a made-up key")
        } catch {
            XCTAssertEqual(error as? LastFMError, .invalidAPIKey, "\(error)")
        }
    }

    @MainActor
    func testSavingAnUnknownKeyIsRefusedAndNothingIsKept() async {
        let account = LastFMAccount(builtIn: nil, keychain: KeychainStore(backend: InMemoryKeychain()))
        do {
            try await account.verifyAndSaveOwnKey(apiKey: "0123456789abcdef0123456789abcdef", sharedSecret: "x")
            XCTFail("Last.fm accepted a made-up key")
        } catch {
            // Since November 26, 2026 any key can log in and scrobble, so the
            // message is about the key itself, not Last.fm Pro.
            XCTAssertEqual(error as? LastFMError, .invalidAPIKey, "\(error)")
            XCTAssertEqual(ConnectionMessage.text(for: error, service: "Last.fm"),
                           "Last.fm doesn't accept this API key. Check you copied the key, not the secret.")
        }
        XCTAssertNil(account.keys)
    }

    func testLastFMLoginPageAnswersForTheAuthorizationURL() async throws {
        var request = URLRequest(url: LastFMAuth.authorizationURL(apiKey: "0123456789abcdef0123456789abcdef"))
        request.httpMethod = "HEAD"
        let (_, response) = try await URLSession.shared.data(for: request)
        let status = try XCTUnwrap(response as? HTTPURLResponse).statusCode
        XCTAssertTrue((200..<400).contains(status), "HTTP \(status)")
    }

    func testListenBrainzSaysAMadeUpTokenIsInvalid() async throws {
        let user = try await ListenBrainzClient().validateToken("00000000-0000-4000-8000-000000000000")
        XCTAssertNil(user)
    }

    func testListenBrainzPublicListensStillDecode() async throws {
        let listens = try await ListenBrainzClient().listens(user: "rob", since: Date().addingTimeInterval(-90 * 86400))
        XCTAssertNotNil(listens) // decoding didn't throw
    }
}
