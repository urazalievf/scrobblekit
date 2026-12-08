import XCTest
@testable import ScrobbleCore

final class ScrobbleCoreTests: XCTestCase {
    /// MAJOR.MINOR.PATCH, plus a fourth number for a bug-fix release.
    func testVersionIsMajorMinorPatchWithOptionalFix() {
        let parts = ScrobbleCore.version.split(separator: ".")
        XCTAssertTrue((3...4).contains(parts.count))
        XCTAssertTrue(parts.allSatisfy { Int($0) != nil })
    }
}
