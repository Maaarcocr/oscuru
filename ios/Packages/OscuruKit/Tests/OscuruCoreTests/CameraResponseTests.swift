import Foundation
import RawTestFiles
import XCTest

@testable import OscuruCore

final class CameraResponseTests: XCTestCase {
    private let cameraName = "iPhone19,2 back telephoto camera"

    private func negative() throws -> RawNegative {
        let raw = TestRaw(width: 32, height: 32, samples: [UInt16](repeating: 64, count: 1024))
        var n = try RawNegative(dng: raw.data())
        n.make = "Apple"
        n.uniqueCameraModel = cameraName
        n.asShotNeutral = [0.5752602, 1, 0.4834354]
        return n
    }

    private func plan(_ n: RawNegative, settings: JSONValue = [:]) throws -> RenderPlan {
        let facts = try RawDeveloper.layout(n).facts
        let defaults = PhotoDefaults(temperature: facts.asShotTemperature.kelvin, tint: facts.asShotTemperature.tint,
                                     sharpening: 0, noiseReduction: 0, colorNoiseReduction: 0)
        var state = EditingState(defaults: defaults)
        try state.set(settings)
        return RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts)
    }

    // Camera-linear inputs and centre samples of a synthetic chart in a
    // Lightroom Classic 16-bit ProPhoto TIFF. The 4300 K illuminant was withheld.
    func testIntermediateIlluminantAgainstLightroom() throws {
        let n = try negative()
        let plan = try plan(n)
        XCTAssertEqual(plan.raw.response?.name, cameraName)
        let transform = try RawColor(n).transform(plan.raw)
        let matrix = RawMatrix(rows: 3, columns: 3, values: transform.cameraToProPhoto)
        let patches: [([Double], [Double])] = [
            ([0.0117048, 0.0203469, 0.0098364], [0.0147415, 0.0147415, 0.0147415]),
            ([0.1097133, 0.1907194, 0.0922005], [0.4138712, 0.4140197, 0.4137413]),
            ([0.2619505, 0.4553600, 0.2201371], [0.7863197, 0.7864678, 0.7862210]),
            ([0.0113339, 0.0121768, 0.0058849], [0.0115498, 0.0064527, 0.0060271]),
            ([0.0003729, 0.0031054, 0.0011535], [0.0004420, 0.0014945, 0.0008631]),
            ([0.0093055, 0.0318939, 0.0068472], [0.0153669, 0.0452152, 0.0034472]),
            ([0.0919724, 0.0012835, 0.0386300], [0.2466932, 0.0032186, 0.2125911]),
            ([0.4945854, 0.2660684, 0.0442411], [0.7703729, 0.5761853, 0.1288272]),
            ([0.0219391, 0.0512248, 0.0026167], [0.0582267, 0.1005386, 0.0000118]),
            ([0.0181364, 0.0140606, 0.0097300], [0.0250219, 0.0067596, 0.0176394]),
            ([0.1656042, 0.0493495, 0.1638098], [0.4941682, 0.0581181, 0.8051782]),
            ([0.0224016, 0.0052714, 0.0076817], [0.0305468, 0.0024107, 0.0162187]),
            ([0.1513446, 0.1403093, 0.0098795], [0.4853286, 0.3588608, 0.0134889]),
        ]
        let chart = ReferenceImage(width: patches.count, height: 1) { x, _ in matrix * patches[x].0 }
        let output = ReferenceRenderer.renderLinear(plan, developed: chart, width: chart.width, height: chart.height)
        var error = 0.0
        for (x, patch) in patches.enumerated() {
            for (value, target) in zip(output[x, 0], patch.1) {
                XCTAssertEqual(value, target, accuracy: 0.017, "patch \(x)")
                error += abs(value - target)
            }
        }
        XCTAssertLessThan(error / Double(3 * patches.count), 0.0013)
    }

    func testResponseIsRestrictedToMatchingColourCaptures() throws {
        let n = try negative()
        let shot = try plan(n)
        let custom = try plan(n, settings: ["Temperature": 3100, "Tint": 15])
        XCTAssertNotNil(shot.raw.response)
        XCTAssertNotNil(custom.raw.response)
        XCTAssertNotEqual(shot.raw.response, custom.raw.response)
        let bytes = try JSONEncoder().encode(custom)
        XCTAssertLessThan(bytes.count, 10000)
        XCTAssertEqual(try JSONDecoder().decode(RenderPlan.self, from: bytes), custom)
        XCTAssertNil(try plan(n, settings: ["ConvertToGrayscale": true]).raw.response)
        var other = n
        other.uniqueCameraModel += " other"
        XCTAssertNil(try plan(other).raw.response)
        other = n
        other.profile.toneCurve = [0, 0, 1, 1]
        XCTAssertNil(try plan(other).raw.response)
        other = n
        other.color?.analogBalance = [1, 1.1, 1]
        XCTAssertNil(CameraResponse.Capture(other))
        other = n
        other.cfa = nil
        XCTAssertNil(CameraResponse.Capture(other))
        other = n
        other.asShotNeutral = [1, 0, 1]
        XCTAssertNil(CameraResponse.Capture(other))
    }

    func testAllCameraMapsPreserveNeutralsHeadroomAndHueWrap() throws {
        XCTAssertTrue(CameraResponse.cameras.keys.contains(cameraName))
        for (camera, data) in CameraResponse.cameras {
            let response = CameraResponse(name: camera, x: 0.3457, y: 0.3585)
            let scene = try XCTUnwrap(response.scene)
            let finish = try XCTUnwrap(response.finish)
            XCTAssertTrue(zip(data.curve.values, data.curve.values.dropFirst()).allSatisfy { $0 <= $1 })
            for v in [0.0, 1e-6, 0.18, 0.96, 1.0, 8.0] {
                let rgb = scene.apply(SIMD3(repeating: v), gain: 1.9)
                XCTAssertEqual(rgb.min(), v, accuracy: 1e-8, camera)
                XCTAssertEqual(rgb.max(), v, accuracy: 1e-8, camera)
                let light = data.curve.evaluate(v)
                let out = finish.apply([light, light, light])
                XCTAssertEqual(out[0], out[1], accuracy: 1e-8)
                XCTAssertEqual(out[1], out[2], accuracy: 1e-8)
            }
            for map in [data.tungsten, data.daylight, scene.balance, scene.look, scene.color, finish.look] {
                for s in [1e-8, 0.4, 1] {
                    let before = map.apply(FittedModel.rgb(359.999999, s, 0.72))
                    let after = map.apply(FittedModel.rgb(0.000001, s, 0.72))
                    for c in 0..<3 { XCTAssertEqual(before[c], after[c], accuracy: 1e-6, camera) }
                }
            }
        }
    }
}
