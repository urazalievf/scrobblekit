import SwiftUI
import XCTest
@testable import ScrobbleCore

/// Views that must keep their size whatever state they show, so nothing
/// beside them moves.
@MainActor
final class SteadyLayoutTests: XCTestCase {
    private func size(_ view: some View) -> CGSize {
        let renderer = ImageRenderer(content: view.fixedSize())
        renderer.scale = 1
        guard let image = renderer.cgImage else {
            XCTFail("Nothing rendered")
            return .zero
        }
        return CGSize(width: image.width, height: image.height)
    }

    private func connect(busy: Bool) -> some View {
        SteadyLabel(busy: busy) {
            Text("Connect")
        } working: {
            HStack { ProgressView(); Text("Checking with Last.fm…") }
        }
    }

    func testButtonLabelKeepsItsSizeWhileBusy() {
        // The two forms differ on their own…
        XCTAssertNotEqual(size(Text("Connect")).width, size(Text("Checking with Last.fm…")).width)
        // …but not inside the label.
        XCTAssertEqual(size(connect(busy: false)), size(connect(busy: true)))
    }

    /// The iPhone status card keeps room for the longest headline at
    /// accessibility sizes, so every headline it can show must have a
    /// template at least as long, with the same ending.
    func testHeadlineTemplatesCoverEveryHeadline() {
        let templates = StatusSummary.headlineTemplates
        func covered(_ headline: String) -> Bool {
            templates.contains { template in
                template == headline || (headline.first!.isNumber && template.first!.isNumber
                    && template.split(separator: " ").last == headline.split(separator: " ").last
                    && template.count >= headline.count)
            }
        }
        let states: [ServiceState] = [.unknown, .ok, .notConnected, .needsLogin, .keyRejected(code: 13), .failing("x")]
        for lastfm in states {
            for listenbrainz in states {
                for (lastfmConnected, listenbrainzConnected) in [(true, true), (true, false), (false, true), (false, false)] {
                    for (pending, failed) in [(0, 0), (1, 0), (99_999, 0), (0, 1), (0, 99_999), (12_345, 12_345)] {
                        let headline = StatusSummary.make(
                            status: QueueStatus(lastfm: lastfm, listenbrainz: listenbrainz, lastFlush: nil),
                            lastfmConnected: lastfmConnected, listenbrainzConnected: listenbrainzConnected,
                            pending: pending, failed: failed
                        ).headline
                        XCTAssertTrue(covered(headline), headline)
                    }
                }
            }
        }
        for headline in [MusicAccessCopy.notAllowedYet, MusicAccessCopy.off, MusicAccessCopy.restricted] {
            XCTAssertTrue(covered(headline), headline)
        }
    }

    func testSpinnerSlotKeepsItsSize() {
        let idle = size(SpinnerSlot(busy: false))
        XCTAssertGreaterThan(idle.width, 0)
        XCTAssertEqual(idle, size(SpinnerSlot(busy: true)))
    }
}
