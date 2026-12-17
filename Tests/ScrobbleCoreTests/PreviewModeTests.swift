import SwiftData
import XCTest
@testable import ScrobbleCore

/// The debug preview the README screenshots come from: made-up logins in a
/// Keychain kept in memory, and made-up plays with no real album art.
@MainActor
final class PreviewModeTests: XCTestCase {
    func testPreviewKeychainStartsEmpty() throws {
        let store = PreviewKeychain.make(listenBrainzUser: nil, lastfmUser: nil, lastfmKey: false)
        XCTAssertNil(ListenBrainzAuth(keychain: store).username)
        let lastfm = LastFMAccount(builtIn: nil, keychain: store)
        XCTAssertNil(lastfm.keys)
        XCTAssertNil(lastfm.username)
    }

    func testPreviewKeychainHoldsTheMadeUpLogins() throws {
        let store = PreviewKeychain.make(listenBrainzUser: "lb-example", lastfmUser: "fm-example", lastfmKey: false)
        XCTAssertEqual(ListenBrainzAuth(keychain: store).username, "lb-example")
        let lastfm = LastFMAccount(builtIn: nil, keychain: store)
        XCTAssertEqual(lastfm.username, "fm-example")
        XCTAssertTrue(lastfm.isConnected)
    }

    func testPreviewKeychainsAreSeparate() throws {
        let first = PreviewKeychain.make(listenBrainzUser: "lb-example", lastfmUser: nil, lastfmKey: true)
        let second = PreviewKeychain.make(listenBrainzUser: nil, lastfmUser: nil, lastfmKey: false)
        XCTAssertNotNil(LastFMAccount(builtIn: nil, keychain: first).keys)
        XCTAssertNil(ListenBrainzAuth(keychain: second).username)
        XCTAssertNil(LastFMAccount(builtIn: nil, keychain: second).keys)
    }

    func testSamplePlaysCarryNoMusicBrainzIDs() throws {
        let container = try ModelContainerFactory.inMemory()
        SamplePlays.seed(into: container.mainContext, source: .mac, count: nil, mixedStates: false)
        let records = try container.mainContext.fetch(FetchDescriptor<ScrobbleRecord>())
        XCTAssertFalse(records.isEmpty)
        // Without a release ID no cover art is fetched: the placeholder shows.
        XCTAssertTrue(records.allSatisfy { $0.releaseMBID == nil && $0.recordingMBID == nil })
        XCTAssertTrue(records.allSatisfy { $0.isFullySent })
    }
}
