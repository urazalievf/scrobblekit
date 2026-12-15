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

    func testSpinnerSlotKeepsItsSize() {
        let idle = size(SpinnerSlot(busy: false))
        XCTAssertGreaterThan(idle.width, 0)
        XCTAssertEqual(idle, size(SpinnerSlot(busy: true)))
    }
}
