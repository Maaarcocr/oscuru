import XCTest
@testable import OscuruCore

/// Point colour reads only its own settings, so its cube can be kept while they stay the same.
final class PointCubeTests: XCTestCase {
    func testPointColourReadsNothingOutsideItsOwnSettings() throws {
        // Every colour setting on, beside every other setting: leaving the others out changes nothing.
        var state = EditingState()
        var values: [String: JSONValue] = [:]
        for spec in DevelopSpecs.global where spec.max > spec.min {
            values[spec.name] = .number(spec.min + (spec.max - spec.min) * 0.7)
        }
        try state.set(.object(values))
        let full = RenderPlan.fittedSettings(state.develop)
        let own = RenderPlan.pointSettings(full)
        XCTAssertLessThan(own.numbers.count, full.numbers.count)
        for raw in [false, true] {
            let a = RenderPlan.displayCube(size: 7) { FittedModel.PointModel(full, raw: raw).apply($0) }
            let b = RenderPlan.displayCube(size: 7) { FittedModel.PointModel(own, raw: raw).apply($0) }
            XCTAssertEqual(a, b)
        }
    }

    func testAKeptCubeIsTheSameAsANewOne() {
        let settings = FittedSettings(["Vibrance": 30, "HueAdjustmentRed": -10])
        let first = RenderPlan.pointColorCube(settings, raw: true, look: nil, lookAmount: 1, size: 5)
        let again = RenderPlan.pointColorCube(settings, raw: true, look: nil, lookAmount: 1, size: 5)
        XCTAssertEqual(first, again)
        XCTAssertEqual(first, RenderPlan.displayCube(size: 5) { FittedModel.PointModel(settings, raw: true).apply($0) })
        XCTAssertNotEqual(first, RenderPlan.pointColorCube(FittedSettings(["Vibrance": 31, "HueAdjustmentRed": -10]), raw: true, look: nil, lookAmount: 1, size: 5))
    }
}
