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
}
