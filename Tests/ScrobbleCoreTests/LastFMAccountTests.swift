import XCTest
@testable import ScrobbleCore

/// The user's own Last.fm API key: checked with Last.fm before it's kept,
/// preferred over a key built into the app, and a key change ends the login
/// (Last.fm session keys belong to the API key that made them).
@MainActor
final class LastFMAccountTests: XCTestCase {
    private let builtIn = LastFMAPIKeys(apiKey: "builtinkey", sharedSecret: "builtinsecret", source: .builtIn)
    private let tokenOK = StubTransport.Response.json(#"{"token":"tok123"}"#)
    private let sessionOK = StubTransport.Response.json(#"{"session":{"name":"feruz","key":"SK1","subscriber":1}}"#)

    private func account(
        builtIn: LastFMAPIKeys? = nil, keychain: KeychainStore = KeychainStore(backend: InMemoryKeychain()),
        _ responses: StubTransport.Response...
    ) -> (LastFMAccount, StubTransport) {
        let transport = StubTransport(responses)
        return (LastFMAccount(builtIn: builtIn, keychain: keychain, transport: transport), transport)
    }

    // MARK: Which key is used

    func testNoKeyMeansNoClientAndNoLoginURL() {
        let (account, _) = account()
        XCTAssertNil(account.keys)
        XCTAssertNil(account.client)
        XCTAssertNil(account.authorizationURL)
        XCTAssertFalse(account.isConnected)
    }

    func testBuiltInKeyIsUsedWhenNoOwnKeyIsSaved() throws {
        let (account, _) = account(builtIn: builtIn)
        XCTAssertEqual(account.keys, builtIn)
        XCTAssertNotNil(account.client)
        let url = try XCTUnwrap(account.authorizationURL)
        XCTAssertTrue(url.absoluteString.contains("api_key=builtinkey"))
    }

    func testOwnKeyWinsOverBuiltInKey() async throws {
        let (account, _) = account(builtIn: builtIn, tokenOK)
        try await account.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")
        XCTAssertEqual(account.keys, LastFMAPIKeys(apiKey: "ownkey", sharedSecret: "ownsecret", source: .own))
    }

    func testSavedOwnKeyIsReadBackOnNextLaunch() async throws {
        let keychain = KeychainStore(backend: InMemoryKeychain())
        let (first, _) = account(keychain: keychain, tokenOK)
        try await first.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")

        let (relaunched, _) = account(builtIn: builtIn, keychain: keychain)
        XCTAssertEqual(relaunched.keys?.source, .own)
        XCTAssertEqual(relaunched.keys?.apiKey, "ownkey")
    }

    // MARK: Checking a key before keeping it

    func testVerifyCallsSignedAuthGetTokenWithTheNewKey() async throws {
        let (account, transport) = account(tokenOK)
        try await account.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")
        let parameters = try XCTUnwrap(transport.requests.first).formParameters
        XCTAssertEqual(parameters["method"], "auth.getToken")
        XCTAssertEqual(parameters["api_key"], "ownkey")
        XCTAssertEqual(parameters["api_sig"], Signature.lastFM(
            ["method": "auth.getToken", "api_key": "ownkey"], secret: "ownsecret"
        ))
    }

    func testPastedWhitespaceAndQuotesAreRemoved() async throws {
        let (account, transport) = account(tokenOK)
        try await account.verifyAndSaveOwnKey(apiKey: " \"ownkey\"\n", sharedSecret: "\townsecret ")
        XCTAssertEqual(account.keys?.apiKey, "ownkey")
        XCTAssertEqual(account.keys?.sharedSecret, "ownsecret")
        XCTAssertEqual(transport.requests.first?.formParameters["api_key"], "ownkey")
    }

    func testEmptyFieldsAreRefusedWithoutAsking() async {
        let (account, transport) = account()
        await assertThrows(LastFMKeyError.missingAPIKey) {
            try await account.verifyAndSaveOwnKey(apiKey: "  ", sharedSecret: "s")
        }
        await assertThrows(LastFMKeyError.missingSharedSecret) {
            try await account.verifyAndSaveOwnKey(apiKey: "k", sharedSecret: "")
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRefusedKeyIsNotKept() async {
        let (account, _) = account(.json(#"{"error":10,"message":"Invalid API key"}"#, status: 403))
        await assertThrows(LastFMError.invalidAPIKey) {
            try await account.verifyAndSaveOwnKey(apiKey: "badkey", sharedSecret: "s")
        }
        XCTAssertNil(account.keys)
    }

    func testWrongSecretIsReportedAsSignatureError() async {
        let (account, _) = account(.json(#"{"error":13,"message":"Invalid method signature supplied"}"#, status: 403))
        await assertThrows(LastFMError.invalidSignature) {
            try await account.verifyAndSaveOwnKey(apiKey: "key", sharedSecret: "wrong")
        }
        XCTAssertNil(account.keys)
    }

    // MARK: Logging in and out

    func testLoginFromCallbackStoresTheSession() async throws {
        let keychain = KeychainStore(backend: InMemoryKeychain())
        let (account, transport) = account(builtIn: builtIn, keychain: keychain, sessionOK)
        let user = try await account.completeLogin(callbackURL: URL(string: "scrobblekit://lastfm-callback?token=T1")!)
        XCTAssertEqual(user, "feruz")
        XCTAssertEqual(account.username, "feruz")
        XCTAssertTrue(account.isConnected)
        XCTAssertEqual(LastFMSessionStore(keychain: keychain).sessionKey, "SK1")
        XCTAssertEqual(transport.requests.first?.formParameters["token"], "T1")
    }

    func testCallbackWithoutTokenIsAnError() async {
        let (account, transport) = account(builtIn: builtIn)
        await assertThrows(LastFMKeyError.noTokenInCallback) {
            _ = try await account.completeLogin(callbackURL: URL(string: "scrobblekit://lastfm-callback")!)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testChangingTheKeyEndsTheLoginMadeWithTheOldOne() async throws {
        let keychain = KeychainStore(backend: InMemoryKeychain())
        let (account, _) = account(builtIn: builtIn, keychain: keychain, sessionOK, tokenOK)
        _ = try await account.completeLogin(callbackURL: URL(string: "scrobblekit://lastfm-callback?token=T1")!)
        try await account.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")
        XCTAssertNil(account.username)
        XCTAssertNil(LastFMSessionStore(keychain: keychain).sessionKey)
    }

    func testSavingTheSameKeyAgainKeepsTheLogin() async throws {
        let keychain = KeychainStore(backend: InMemoryKeychain())
        let (account, _) = account(keychain: keychain, tokenOK, sessionOK, tokenOK)
        try await account.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")
        _ = try await account.completeLogin(callbackURL: URL(string: "scrobblekit://lastfm-callback?token=T1")!)
        try await account.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")
        XCTAssertEqual(account.username, "feruz")
    }

    func testRemovingTheOwnKeyFallsBackToTheBuiltInKeyAndLogsOut() async throws {
        let keychain = KeychainStore(backend: InMemoryKeychain())
        let (account, _) = account(builtIn: builtIn, keychain: keychain, tokenOK, sessionOK)
        try await account.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")
        _ = try await account.completeLogin(callbackURL: URL(string: "scrobblekit://lastfm-callback?token=T1")!)
        account.removeOwnKey()
        XCTAssertEqual(account.keys, builtIn)
        XCTAssertNil(account.username)
        XCTAssertNil(LastFMSessionStore(keychain: keychain).sessionKey)
    }

    // MARK: A login belongs to its key

    private func logInWithBuiltInKey(_ keychain: KeychainStore) async throws {
        let (account, _) = account(builtIn: builtIn, keychain: keychain, sessionOK)
        try await account.completeLogin(callbackURL: URL(string: "scrobblekit://lastfm-callback?token=T1")!)
        XCTAssertEqual(LastFMSessionStore(keychain: keychain).apiKey, "builtinkey")
    }

    // For example when the own key couldn't be read at one launch and the
    // build's key was used meanwhile: the other key's login isn't used.
    func testLoginMadeWithAnotherKeyIsNotUsed() async throws {
        let keychain = KeychainStore(backend: InMemoryKeychain())
        try await logInWithBuiltInKey(keychain)
        try keychain.setString(#"{"apiKey":"ownkey","sharedSecret":"ownsecret"}"#, service: .lastfm, account: "ownAPIKey")

        let (withOwnKey, _) = account(builtIn: builtIn, keychain: keychain)
        XCTAssertEqual(withOwnKey.keys?.apiKey, "ownkey")
        XCTAssertNil(withOwnKey.username)
        XCTAssertNil(withOwnKey.sessionKey)

        try keychain.delete(service: .lastfm, account: "ownAPIKey")
        let (backToBuiltIn, _) = account(builtIn: builtIn, keychain: keychain)
        XCTAssertEqual(backToBuiltIn.username, "feruz", "the built-in key's login still works with that key")
        XCTAssertEqual(backToBuiltIn.sessionKey, "SK1")
    }

    // Logins saved before 0.3.0 didn't record their key; they were made with
    // the build's key.
    func testOlderLoginIsTakenAsTheBuiltInKeys() throws {
        let keychain = KeychainStore(backend: InMemoryKeychain())
        try keychain.setString("SK0", service: .lastfm, account: "sessionKey")
        try keychain.setString("feruz", service: .lastfm, account: "username")

        let (account, _) = account(builtIn: builtIn, keychain: keychain)
        XCTAssertEqual(account.username, "feruz")
        XCTAssertEqual(account.sessionKey, "SK0")
        XCTAssertEqual(LastFMSessionStore(keychain: keychain).apiKey, "builtinkey")
    }

    // The user saves another key while Last.fm is still answering the login.
    func testKeyChangedDuringLoginDoesNotKeepTheOldKeysSession() async throws {
        let keychain = KeychainStore(backend: InMemoryKeychain())
        // The held getSession reaches the stub after the new key's getToken.
        let transport = GatedTransport(StubTransport(tokenOK, sessionOK))
        let account = LastFMAccount(builtIn: builtIn, keychain: keychain, transport: transport)

        let login = Task {
            try await account.completeLogin(callbackURL: URL(string: "scrobblekit://lastfm-callback?token=T1")!)
        }
        await transport.waitUntilHeld()
        try await account.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")
        transport.release()

        do {
            _ = try await login.value
            XCTFail("expected the login to be refused")
        } catch {
            XCTAssertEqual(error as? LastFMKeyError, .keyChangedDuringLogin)
        }
        XCTAssertNil(account.username)
        XCTAssertNil(LastFMSessionStore(keychain: keychain).sessionKey)
    }

    func testLogOutKeepsTheKey() async throws {
        let (account, _) = account(tokenOK, sessionOK)
        try await account.verifyAndSaveOwnKey(apiKey: "ownkey", sharedSecret: "ownsecret")
        _ = try await account.completeLogin(callbackURL: URL(string: "scrobblekit://lastfm-callback?token=T1")!)
        account.logOut()
        XCTAssertNil(account.username)
        XCTAssertEqual(account.keys?.apiKey, "ownkey")
    }

    // MARK: Built-in key from Info.plist

    func testBuiltInKeyIsReadFromTheInfoDictionary() {
        XCTAssertEqual(
            LastFMAPIKeys.builtIn(info: ["LastFMAPIKey": "k", "LastFMSharedSecret": "s"]),
            LastFMAPIKeys(apiKey: "k", sharedSecret: "s", source: .builtIn)
        )
        XCTAssertNil(LastFMAPIKeys.builtIn(info: ["LastFMAPIKey": "", "LastFMSharedSecret": ""]),
                     "a build without .env has empty strings")
        XCTAssertNil(LastFMAPIKeys.builtIn(info: [:]))
    }

    private func assertThrows<E: Error & Equatable>(
        _ expected: E, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected), nothing thrown", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? E, expected, file: file, line: line)
        }
    }
}

@MainActor
final class LastFMKeyChangeQueueTests: XCTestCase {
    func testUsingANewKeyTurnsLastFMBackOn() throws {
        let container = try ModelContainerFactory.inMemory()
        let defaults = MemoryDefaults()
        let old = LastFMClient(apiKey: "old", sharedSecret: "s", transport: StubTransport())
        let queue = ScrobbleQueue(
            context: container.mainContext, lastfm: old, listenbrainz: ListenBrainzClient(transport: StubTransport()),
            resolver: nil, credentials: { Credentials(lastfmSessionKey: nil, listenbrainzToken: nil) },
            defaults: defaults
        )
        queue.lastfmLoginFailed(LastFMError.invalidAPIKey, client: old)
        XCTAssertEqual(queue.status.lastfm, .keyRejected(code: 10))

        queue.useLastFM(LastFMClient(apiKey: "new", sharedSecret: "s", transport: StubTransport()))
        XCTAssertEqual(queue.status.lastfm, .unknown)
        XCTAssertEqual(defaults.integer(forKey: "lastfm.apiKeyRejectedCode"), 0, "not rejected after a relaunch either")
    }

    // Error 13 on a scrobble, then on the key check (auth.getToken, which
    // carries no play): the secret is wrong.
    func testWrongSecretWhileSendingStopsLastFM() async throws {
        let container = try ModelContainerFactory.inMemory()
        let defaults = MemoryDefaults()
        let invalidSignature = StubTransport.Response.json(
            #"{"error":13,"message":"Invalid method signature supplied"}"#, status: 403
        )
        let lastfm = StubTransport(invalidSignature, invalidSignature)
        let queue = ScrobbleQueue(
            context: container.mainContext,
            lastfm: LastFMClient(apiKey: "k", sharedSecret: "wrong", transport: lastfm),
            listenbrainz: ListenBrainzClient(transport: StubTransport()),
            resolver: nil, credentials: { Credentials(lastfmSessionKey: "SK", listenbrainzToken: nil) },
            defaults: defaults
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let record = try await queue.enqueue(
            Scrobble(artist: "A", track: "T", durationSec: 200, listenedAt: now - 600), source: .poll, now: now
        )
        _ = await queue.flush(now: now)
        XCTAssertEqual(lastfm.requests.map { $0.formParameters["method"] }, ["track.scrobble", "auth.getToken"])
        XCTAssertEqual(queue.status.lastfm, .keyRejected(code: 13))
        XCTAssertEqual(record.attempts, 0, "a key problem isn't the play's fault")
    }
}

/// Messages people see when connecting fails.
final class ConnectionMessageTests: XCTestCase {
    func testLastFMErrorsExplainThemselves() {
        XCTAssertFalse(LastFMError.invalidAPIKey.localizedDescription.contains("Pro"),
                       "since November 26, 2026 a key without Pro still scrobbles")
        XCTAssertTrue(LastFMError.invalidAPIKey.localizedDescription.contains("API key"))
        XCTAssertTrue(LastFMError.proRequired.localizedDescription.contains("Scrobbling still works"))
        XCTAssertTrue(LastFMError.invalidSignature.localizedDescription.contains("shared secret"))
        XCTAssertFalse(LastFMError.serviceOffline.localizedDescription.contains("ScrobbleCore"))
    }

    func testListenBrainzErrorsExplainThemselves() {
        XCTAssertTrue(ListenBrainzError.invalidToken.localizedDescription.contains("token"))
        XCTAssertFalse(ListenBrainzError.httpStatus(503).localizedDescription.contains("ScrobbleCore"))
    }

    func testKeychainEntitlementErrorSaysWhatToDo() {
        let text = KeychainError.unexpectedStatus(-34018).localizedDescription
        XCTAssertTrue(text.contains("Keychain"))
        XCTAssertFalse(text.contains("ScrobbleCore"))
    }

    func testOfflineIsSaidPlainly() {
        let text = ConnectionMessage.text(for: URLError(.notConnectedToInternet), service: "ListenBrainz")
        XCTAssertTrue(text.lowercased().contains("offline"), text)
        let timeout = ConnectionMessage.text(for: URLError(.timedOut), service: "Last.fm")
        XCTAssertTrue(timeout.contains("Last.fm"), timeout)
    }

    func testServiceErrorsSayWhatToDo() {
        XCTAssertEqual(
            ConnectionMessage.text(for: ListenBrainzError.invalidToken, service: "ListenBrainz"),
            "ListenBrainz didn't accept that token. Copy it again from listenbrainz.org/settings."
        )
        XCTAssertEqual(ConnectionMessage.text(for: LastFMKeyError.noAPIKey, service: "Last.fm"),
                       LastFMKeyError.noAPIKey.localizedDescription, "a short description is used as it is")
    }
}

/// What people paste as a ListenBrainz token isn't always just the token.
final class ListenBrainzTokenTests: XCTestCase {
    private let uuid = "1b2c3d4e-5f60-4a7b-8c9d-0e1f2a3b4c5d"

    func testPlainTokenIsKept() {
        XCTAssertEqual(ListenBrainzAuth.normalizedToken(uuid), uuid)
        XCTAssertEqual(ListenBrainzAuth.normalizedToken("  good-token \n"), "good-token")
    }

    func testAuthorizationHeaderPrefixIsRemoved() {
        XCTAssertEqual(ListenBrainzAuth.normalizedToken("Token \(uuid)"), uuid)
        XCTAssertEqual(ListenBrainzAuth.normalizedToken("token: \(uuid)"), uuid)
    }

    func testTokenInsideMoreTextIsFound() {
        XCTAssertEqual(ListenBrainzAuth.normalizedToken("Your user token: \"\(uuid)\" (keep it secret)"), uuid)
        XCTAssertEqual(ListenBrainzAuth.normalizedToken(uuid.uppercased()), uuid.uppercased(), "case is left alone")
    }

    func testConnectSendsTheCleanedToken() async throws {
        let transport = StubTransport(.json(#"{"code":200,"valid":true,"user_name":"urazaliev"}"#))
        let auth = ListenBrainzAuth(client: ListenBrainzClient(transport: transport),
                                    keychain: KeychainStore(backend: InMemoryKeychain()))
        _ = try await auth.connect(token: "Token \(uuid)\n")
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "Authorization"), "Token \(uuid)")
        XCTAssertEqual(auth.token, uuid)
    }

    func testEmptyPasteIsInvalidWithoutAsking() async {
        let transport = StubTransport()
        let auth = ListenBrainzAuth(client: ListenBrainzClient(transport: transport),
                                    keychain: KeychainStore(backend: InMemoryKeychain()))
        do {
            _ = try await auth.connect(token: "  \n")
            XCTFail("expected invalidToken")
        } catch {
            XCTAssertEqual(error as? ListenBrainzError, .invalidToken)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }
}
