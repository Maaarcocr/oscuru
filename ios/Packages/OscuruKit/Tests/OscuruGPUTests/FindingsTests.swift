import Foundation
import OscuruCore
import XCTest

@testable import OscuruGPU

/// What a photo's findings ask the finder and the engine for: each thing looked for once, each
/// picture drawn once, as every platform's engine relies on.
final class FindingsTests: XCTestCase {
    private final class CountingFinder: Finder, @unchecked Sendable {
        let name = "counting"
        var asked: [String] = []

        private func matte(_ what: String) -> ReferenceMatte? {
            asked.append(what)
            return what == "people" ? nil : ReferenceMatte(width: 2, height: 2, values: [1, 0, 0, 1])
        }

        func subject(in picture: FinderPicture) -> ReferenceMatte? { matte("subject") }
        func people(in picture: FinderPicture) -> ReferenceMatte? { matte("people") }
        func sky(in picture: FinderPicture) -> ReferenceMatte? { matte("sky") }
        func object(in picture: FinderPicture, points: [[Double]], exclude: [[Double]]) -> ReferenceMatte? { matte("object \(points)") }
        func depth(in picture: FinderPicture) -> DepthMap? {
            asked.append("depth")
            return nil
        }
    }

    private static func object(_ points: [[Double]]) -> MaskArea {
        var area = MaskArea(type: "object")
        area.points = points
        return area
    }

    private func picture() -> RenderedPicture {
        RenderedPicture(width: 2, height: 1, pixels: Data([10, 20, 30, 255, 40, 50, 60, 255]))
    }

    func testEachThingIsLookedForOnceAndEachPictureDrawnOnce() {
        let finder = CountingFinder()
        let findings = PhotoFindings()
        var drawn = 0
        let draw = { () -> RenderedPicture? in
            drawn += 1
            return self.picture()
        }
        XCTAssertNotNil(findings.found("subject", finder: finder, analysis: draw))
        XCTAssertNotNil(findings.found("subject", finder: finder, analysis: draw))
        // Nothing found is kept too.
        XCTAssertNil(findings.found("people", finder: finder, analysis: draw))
        XCTAssertNil(findings.found("people", finder: finder, analysis: draw))
        XCTAssertNil(findings.found("clouds", finder: finder, analysis: draw))
        XCTAssertEqual(finder.asked, ["subject", "people"])
        XCTAssertEqual(drawn, 1)

        let area = Self.object([[0.5, 0.5]])
        var framed = 0
        let frame = { () -> RenderedPicture? in
            framed += 1
            return self.picture()
        }
        XCTAssertNotNil(findings.selection(area, framing: "a", finder: finder, draw: frame))
        XCTAssertNotNil(findings.selection(area, framing: "a", finder: finder, draw: frame))
        XCTAssertNotNil(findings.selection(Self.object([[0.1, 0.1]]), framing: "a", finder: finder, draw: frame))
        XCTAssertEqual(framed, 1, "one picture per framing")
        XCTAssertNotNil(findings.selection(area, framing: "b", finder: finder, draw: frame))
        XCTAssertEqual(framed, 2)

        // Depth is estimated once, even when there is none.
        XCTAssertNil(findings.depth(finder: finder, analysis: draw))
        XCTAssertNil(findings.depth(finder: finder, analysis: draw))
        XCTAssertEqual(finder.asked.filter { $0 == "depth" }.count, 1)

        // Pictures let go of are drawn again when next needed; what was found stays.
        findings.forgetPictures()
        XCTAssertNotNil(findings.found("subject", finder: finder, analysis: draw))
        XCTAssertNil(findings.found("people", finder: finder, analysis: draw))
        XCTAssertEqual(drawn, 1)
        XCTAssertNotNil(findings.found("sky", finder: finder, analysis: draw))
        XCTAssertEqual(drawn, 2)
    }

    func testAPictureThatCouldNotBeDrawnIsTriedAgain() {
        let finder = CountingFinder()
        let findings = PhotoFindings()
        XCTAssertNil(findings.found("subject", finder: finder, analysis: { nil }))
        XCTAssertNotNil(findings.found("subject", finder: finder, analysis: { self.picture() }))
    }

    func testTheModelsSeeRGB() {
        let picture = PhotoFindings.finderPicture(picture())
        XCTAssertEqual(picture.rgb, [10, 20, 30, 40, 50, 60])
    }
}
