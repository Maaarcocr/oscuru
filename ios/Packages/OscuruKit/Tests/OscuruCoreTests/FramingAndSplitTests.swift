import XCTest

@testable import OscuruCore

final class FramingAndSplitTests: XCTestCase {
    func testAPhotoFramedInTheCameraStartsWithThatCrop() throws {
        let framing = Crop.centered(zoom: 2.5)
        XCTAssertEqual(framing.width, 0.4, accuracy: 1e-9)
        XCTAssertEqual(framing.x, 0.3, accuracy: 1e-9)
        let defaults = PhotoDefaults(framing: framing)
        var state = EditingState(defaults: defaults)
        XCTAssertEqual(state.crop, framing, "it opens framed as it was taken")
        try state.setCrop(["x": 0, "y": 0, "width": 1, "height": 1])
        try state.reset(section: "crop", defaults: defaults)
        XCTAssertEqual(state.crop, framing, "and goes back to that framing, not to the whole frame")
        var info = PhotoInfo(fileName: "IMG.DNG", typeIdentifier: "com.adobe.raw-image", isRaw: true, width: 8064, height: 6048, defaults: defaults)
        XCTAssertEqual(info.json["framedInCamera"]?["width"], .number(0.4))
        info.defaults.framing = nil
        XCTAssertNil(info.json["framedInCamera"])
    }

    func testSplittingMakesEqualPartsOrTheRegionsAsked() throws {
        let three = try FrameRegion.parts(["columns": 3])
        XCTAssertEqual(three.count, 3)
        XCTAssertEqual(three[2].x, 2.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(try FrameRegion.parts(["columns": 2, "rows": 2]).map(\.y), [0, 0, 0.5, 0.5])
        XCTAssertEqual(try FrameRegion.parts([["x": 0.1, "y": 0.1, "width": 0.5, "height": 0.5]]).count, 1)
        XCTAssertThrowsError(try FrameRegion.parts(["columns": 1]))
        XCTAssertThrowsError(try FrameRegion.parts([["x": 0.6, "y": 0, "width": 0.6, "height": 1]]))
        XCTAssertThrowsError(try FrameRegion.parts("thirds"))
    }

    func testAPartKeepsTheEditsWhereTheyWereOnThePicture() throws {
        var state = EditingState()
        try state.adjust(["exposureEV": 0.5])
        try state.setCrop(["x": 0.1, "width": 0.8])
        try state.setLocal(name: "sun", settings: ["mask": ["area": ["type": "radial", "x": 0.75, "y": 0.5, "width": 0.2, "height": 0.4]], "adjust": ["exposureEV": 0.3]])
        let right = try state.part(FrameRegion(x: 0.5, y: 0, width: 0.5, height: 1), frameAspect: state.frameAspect(photoWidth: 3000, photoHeight: 2000))
        XCTAssertEqual(right.value("exposureEV"), 0.5, "edits come along")
        XCTAssertEqual(right.crop.x, 0.5, accuracy: 1e-9, "the right half of the crop")
        XCTAssertEqual(right.crop.width, 0.4, accuracy: 1e-9)
        let sun = right.local[0].mask.area
        XCTAssertEqual(sun.x, 0.5, accuracy: 1e-9, "the sun is in the middle of the right half")
        XCTAssertEqual(sun.width, 0.4, accuracy: 1e-9, "and as big on the picture as it was")
        XCTAssertThrowsError(try state.part(FrameRegion(x: 0, y: 0, width: 0.03, height: 1), frameAspect: 1.8)) { error in
            XCTAssertTrue("\(error)".contains("smallest crop"))
        }
    }
}
