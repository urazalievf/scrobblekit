import Security
import XCTest
@testable import ScrobbleCore

/// Logging out, disconnecting and saving a login when the Keychain refuses
/// (a locked iPhone, a build without the Keychain entitlement). A removal
/// that silently failed left the queue sending to an account the user had
/// logged out of, and the login came back on the next launch.
@MainActor
final class KeychainFailureTests: XCTestCase {
    private let builtIn = LastFMAPIKeys(apiKey: "builtinkey", sharedSecret: "builtinsecret", source: .builtIn)
    private let sessionOK = StubTransport.Response.json(#"{"session":{"name":"feruz","key":"SK1","subscriber":0}}"#)
    private let tokenOK = StubTransport.Response.json(#"{"token":"tok123"}"#)
    private let locked = KeychainError.unexpectedStatus(errSecInteractionNotAllowed)
    private let callback = URL(string: "scrobblekit://lastfm-callback?token=T1")!

    private func assertFails(_ result: Result<Void, Error>, with expected: KeychainError,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try result.get(), file: file, line: line) { error in
            XCTAssertEqual(error as? KeychainError, expected, file: file, line: line)
        }
    }

    // MARK: Last.fm

    func testLastFMLogOutReportsTheFailureAndKeepsTheLogin() async throws {
        let backend = InMemoryKeychain()
        let keychain = KeychainStore(backend: backend)
        let account = LastFMAccount(builtIn: builtIn, keychain: keychain, transport: StubTransport(sessionOK))
        try await account.completeLogin(callbackURL: callback)

        backend.forcedStatus = errSecInteractionNotAllowed
        assertFails(account.logOut(), with: locked)
        XCTAssertEqual(account.username, "feruz", "still saved, so still shown as logged in")

        backend.forcedStatus = nil
        XCTAssertEqual(LastFMSessionStore(keychain: keychain).sessionKey, "SK1")
        XCTAssertNoThrow(try account.logOut().get())
        XCTAssertNil(account.username)
        XCTAssertNil(LastFMSessionStore(keychain: keychain).sessionKey)
    }

    func testLastFMAuthLogOutThrows() async throws {
        let backend = InMemoryKeychain()
        let auth = LastFMAuth(client: LastFMClient(apiKey: "k", sharedSecret: "s", transport: StubTransport(sessionOK)),
                              keychain: KeychainStore(backend: backend))
        try await auth.completeLogin(token: "tok")
        backend.forcedStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try auth.logOut())
        backend.forcedStatus = nil
        XCTAssertEqual(auth.sessionKey, "SK1")
    }

    // The session key is written last and a failure takes back what was
    // written, so the user name of one login never sits beside the session
    // of another.
    func testHalfSavedLastFMLoginIsTakenBack() async throws {
        let backend = InMemoryKeychain()
        let keychain = KeychainStore(backend: backend)
        let account = LastFMAccount(builtIn: builtIn, keychain: keychain, transport: StubTransport(sessionOK))
        backend.failingAccounts = ["sessionKey"]
        do {
            try await account.completeLogin(callbackURL: callback)
            XCTFail("expected the save to fail")
        } catch {
            XCTAssertEqual(error as? KeychainError, locked)
        }
        backend.failingAccounts = []
        XCTAssertNil(account.username)
        XCTAssertNil(LastFMSessionStore(keychain: keychain).username, "no user name without a session")
        XCTAssertNil(LastFMAccount(builtIn: builtIn, keychain: keychain).username, "nor after a relaunch")
    }

    func testRemovingTheOwnKeyReportsTheFailureAndKeepsUsingIt() async throws {
        let backend = InMemoryKeychain()
        let keychain = KeychainStore(backend: backend)
        let account = LastFMAccount(builtIn: builtIn, keychain: keychain, transport: StubTransport(tokenOK, sessionOK))
        try await account.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")
        try await account.completeLogin(callbackURL: callback)

        backend.forcedStatus = errSecInteractionNotAllowed
        assertFails(account.removeOwnKey(), with: locked)
        XCTAssertEqual(account.keys?.apiKey, "ownkey", "it would be back on the next launch")
        XCTAssertEqual(account.username, "feruz")

        backend.forcedStatus = nil
        XCTAssertNoThrow(try account.removeOwnKey().get())
        XCTAssertEqual(account.keys, builtIn)
        XCTAssertNil(account.username)
    }

    // MARK: ListenBrainz

    private func listenBrainz(_ keychain: KeychainStore) -> ListenBrainzAuth {
        ListenBrainzAuth(
            client: ListenBrainzClient(transport: StubTransport(.json(#"{"code":200,"valid":true,"user_name":"urazaliev"}"#))),
            keychain: keychain
        )
    }

    func testListenBrainzDisconnectReportsTheFailureAndKeepsTheToken() async throws {
        let backend = InMemoryKeychain()
        let auth = listenBrainz(KeychainStore(backend: backend))
        try await auth.connect(token: "good-token")

        backend.forcedStatus = errSecInteractionNotAllowed
        assertFails(auth.disconnect(), with: locked)
        backend.forcedStatus = nil
        XCTAssertEqual(auth.token, "good-token")
        XCTAssertEqual(auth.username, "urazaliev")

        XCTAssertNoThrow(try auth.disconnect().get())
        XCTAssertNil(auth.token)
        XCTAssertNil(auth.username)
    }

    func testHalfSavedListenBrainzConnectionIsTakenBack() async throws {
        let backend = InMemoryKeychain()
        let auth = listenBrainz(KeychainStore(backend: backend))
        backend.failingAccounts = ["token"]
        do {
            try await auth.connect(token: "good-token")
            XCTFail("expected the save to fail")
        } catch {
            XCTAssertEqual(error as? KeychainError, locked)
        }
        backend.failingAccounts = []
        XCTAssertNil(auth.token)
        XCTAssertNil(auth.username, "no user name without a token")
    }
}
