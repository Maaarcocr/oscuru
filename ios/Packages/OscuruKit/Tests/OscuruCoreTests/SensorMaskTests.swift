import XCTest
@testable import OscuruCore

/// Masks placed the way Camera Raw stores them: on the sensor, and luminance bands of ranks.
final class SensorMaskTests: XCTestCase {
    func testSensorPointsFollowEveryOrientation() {
        // The upright top-left corner, on the sensor.
        let corners: [Int: (Double, Double)] = [1: (0, 0), 2: (1, 0), 3: (1, 1), 4: (0, 1), 5: (0, 0), 6: (0, 1), 7: (1, 1), 8: (1, 0)]
        for (orientation, corner) in corners {
            let point = RenderPlan.sensorPoint(0, 0, orientation: orientation)
            XCTAssertEqual(point.0, corner.0, "orientation \(orientation)")
            XCTAssertEqual(point.1, corner.1, "orientation \(orientation)")
        }
        // Orientation 6 (the phone held upright): the upright top edge is the sensor's first column.
        let top = RenderPlan.sensorPoint(0.25, 0, orientation: 6)
        XCTAssertEqual(top.0, 0)
        XCTAssertEqual(top.1, 0.75)
    }

    func testASensorGradientTurnsWithThePhoto() {
        // On the sensor: full along its first column (x = 0), none past a fifth of its width.
        var gradient = MaskArea(type: "linear")
        gradient.space = "sensor"
        gradient.from = [0, 0.5]
        gradient.to = [0.2, 0.5]
        // A 30 × 40 upright picture developed from a 40 × 30 sensor turned by orientation 6.
        let geometry = RenderPlan.Geometry(outputAspect: 0.75, homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])
        let sensor = ReferenceRenderer.SensorFrame(geometry: geometry, developedWidth: 30, developedHeight: 40, orientation: 6)
        XCTAssertEqual(sensor.width, 40)
        XCTAssertEqual(sensor.height, 30)
        let mask = ReferenceRenderer.mask(Mask(area: gradient), width: 30, height: 40, measured: nil, inputs: .init(sensor: sensor))
        // The sensor's first column is the upright top row.
        XCTAssertGreaterThan(mask[0 * 30 + 15], 0.95)
        XCTAssertEqual(mask[39 * 30 + 15], 0, accuracy: 1e-6)
        XCTAssertEqual(mask[20 * 30 + 0], 0, accuracy: 1e-6)
        // Without a sensor it lies on the frame as it is: full down the left side.
        let frame = ReferenceRenderer.mask(Mask(area: gradient), width: 30, height: 40, measured: nil, inputs: .init())
        XCTAssertGreaterThan(frame[20 * 30 + 0], 0.95)
        XCTAssertEqual(frame[0 * 30 + 15], 0, accuracy: 1e-6)
    }

    func testASensorRadialTakesCameraRawsEllipseInTheSensorsPixels() {
        var radial = MaskArea(type: "radial")
        radial.space = "sensor"
        (radial.x, radial.y, radial.width, radial.height, radial.angle, radial.feather) = (0.5, 0.5, 0.5, 0.5, 30, 0)
        let width = 80, height = 60
        let mask = ReferenceRenderer.mask(Mask(area: radial), width: width, height: height, measured: nil, inputs: .init())
        let c = FittedModel.radialEllipse(halfWidth: 20, halfHeight: 15, angle: 30)
        let determinant = c.xx * c.yy - c.xy * c.xy
        for y in 0..<height {
            for x in 0..<width {
                let dx = Double(x) + 0.5 - 40, dy = Double(y) + 0.5 - 30
                let d = ((c.yy * dx * dx - 2 * c.xy * dx * dy + c.xx * dy * dy) / determinant).squareRoot()
                XCTAssertEqual(Double(mask[y * width + x]), FittedModel.radialMask(distance: d, feather: 0), accuracy: 1e-6)
            }
        }
    }

    func testARankedBandKeepsItsShareOfAnyPhoto() {
        // A dark ramp: every value below 0.4, so a tone band over the top fifth keeps nothing.
        let picture = ReferenceImage(width: 100, height: 1) { x, _ in [Double(x) / 250, Double(x) / 250, Double(x) / 250] }
        var tones = Mask(area: MaskArea(type: "frame"))
        tones.luminance = ValueRange(from: 0.8, to: 1, feather: 0.001)
        XCTAssertEqual(ReferenceRenderer.mask(tones, width: 100, height: 1, measured: picture, inputs: .init()).max(), 0)
        // Ranked, it keeps the brightest fifth.
        tones.luminance?.rank = true
        let ranked = ReferenceRenderer.mask(tones, width: 100, height: 1, measured: picture, inputs: .init())
        let kept = ranked.reduce(0, +)
        XCTAssertEqual(Double(kept), 20, accuracy: 2)
        XCTAssertEqual(ranked[99], 1)
        XCTAssertEqual(ranked[0], 0)
    }

    func testSpaceAndRankSurviveSaving() throws {
        let saved: JSONValue = [
            "area": ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.5], "space": "sensor"],
            "luminance": ["from": 0.5, "to": 1, "rank": true],
        ]
        let mask = try Mask.parse("mask", saved)
        XCTAssertEqual(mask.area.space, "sensor")
        XCTAssertEqual(mask.luminance?.rank, true)
        XCTAssertEqual(try Mask.parse("mask", mask.json), mask)
        XCTAssertThrowsError(try Mask.parse("mask", ["area": ["type": "radial", "x": 0.5, "y": 0.5, "width": 0.5, "height": 0.5, "space": "photo"]]))
        XCTAssertThrowsError(try Mask.parse("mask", ["area": ["type": "frame"], "depth": ["from": 0, "to": 0.5, "rank": true]]))
    }
}
