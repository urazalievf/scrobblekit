import XCTest
@testable import ScrobbleCore

final class AccountStatusTests: XCTestCase {
    func testListenBrainzStates() {
        XCTAssertEqual(AccountStatus.listenBrainz(user: nil, state: .unknown), .init(tone: .neutral, text: "Not connected"))
        XCTAssertEqual(AccountStatus.listenBrainz(user: "u", state: .unknown).tone, .good)
        XCTAssertEqual(AccountStatus.listenBrainz(user: "u", state: .ok), .init(tone: .good, text: "Working"))
        XCTAssertEqual(AccountStatus.listenBrainz(user: "u", state: .needsLogin), .init(tone: .problem, text: "Token no longer valid"))
        XCTAssertEqual(AccountStatus.listenBrainz(user: "u", state: .failing("x")).tone, .attention)
    }

    func testLastFMNeedsAKeyBeforeALogin() {
        XCTAssertEqual(AccountStatus.lastFM(user: nil, hasKey: false, state: .unknown).text, "Needs an API key")
        XCTAssertEqual(AccountStatus.lastFM(user: nil, hasKey: true, state: .notConnected).text, "Not logged in")
        XCTAssertEqual(AccountStatus.lastFM(user: "u", hasKey: true, state: .ok).tone, .good)
        XCTAssertEqual(AccountStatus.lastFM(user: "u", hasKey: true, state: .needsLogin), .init(tone: .problem, text: "Log in again"))
    }

    func testARefusedKeyIsShownEvenWhenLoggedOut() {
        XCTAssertEqual(AccountStatus.lastFM(user: nil, hasKey: true, state: .keyRejected(code: 10)),
                       .init(tone: .problem, text: "Key refused (error 10)"))
        XCTAssertEqual(AccountStatus.lastFM(user: "u", hasKey: true, state: .keyRejected(code: 13)).text,
                       "Secret doesn't match key")
    }

    func testProfileLinks() {
        XCTAssertEqual(ServiceKind.listenbrainz.profileURL(user: "rob")?.absoluteString, "https://listenbrainz.org/user/rob/")
        XCTAssertEqual(ServiceKind.lastfm.profileURL(user: "a b")?.absoluteString, "https://www.last.fm/user/a%20b")
    }
}
