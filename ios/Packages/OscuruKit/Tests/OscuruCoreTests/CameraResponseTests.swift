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
        try checkPatches(n, patches, meanTolerance: 0.0013)
    }

    /// Camera-linear daylight chart inputs and the corresponding centre patches
    /// in Lightroom Classic 16-bit ProPhoto exports, including a revised Nikon profile.
    func testExternalCameraColourAgainstLightroom() throws {
        var n = try negative()
        n.make = "Canon"
        n.uniqueCameraModel = "Canon EOS 5D Mark IV"
        n.asShotNeutral = [0.45772410, 1, 0.81032237]
        try checkPatches(n, [
            ([0.02851349, 0.06229405, 0.05047826], [0.09495954, 0.09500777, 0.09494025]),
            ([0.21058035, 0.26421697, 0.23038018], [0.77559061, 0.53856989, 0.56819170]),
            ([0.10251737, 0.57685748, 0.30467656], [0.38316432, 0.87054541, 0.55952604]),
            ([0.29322308, 0.40886405, 0.07806673], [0.78703565, 0.75260977, 0.14093378]),
            ([0.04266334, 0.10009868, 0.06607891], [0.16345254, 0.20782592, 0.13162445]),
            ([0.10730863, 0.57319188, 0.35042179], [0.43276465, 0.87519945, 0.66971488]),
        ], meanTolerance: 0.002)
        n.make = "NIKON"
        n.uniqueCameraModel = "NIKON Z_6"
        n.asShotNeutral = [0.50922547, 1, 0.88246446]
        try checkPatches(n, [
            ([0.03172171, 0.06229405, 0.05497228], [0.09495954, 0.09500777, 0.09494025]),
            ([0.42634691, 0.05730237, 0.09053904], [0.68763229, 0.18126324, 0.21566484]),
            ([0.07497465, 0.22580177, 0.15742470], [0.34753296, 0.51230440, 0.35825145]),
            ([0.05201768, 0.09863211, 0.10335572], [0.19692992, 0.17867430, 0.24075362]),
            ([0.08987625, 0.12334542, 0.06794494], [0.36419065, 0.28148139, 0.12573965]),
            ([0.09053159, 0.57224917, 0.38403362], [0.53938376, 0.87903429, 0.71259663]),
        ], meanTolerance: 0.002)
    }

    /// The synthetic charts check the colour matrices and base curves. The toe follows the darkest
    /// percent of real photos (`RenderPlan.Toe`), which a handful of flat patches does not resemble.
    private func withoutToe(_ plan: RenderPlan) -> RenderPlan {
        var plan = plan
        plan.stages = plan.stages.map { stage in
            guard case .toneCurve(var tone) = stage else { return stage }
            tone.toe = nil
            return .toneCurve(tone)
        }
        return plan
    }

    private func checkPatches(_ n: RawNegative, _ patches: [([Double], [Double])], meanTolerance: Double) throws {
        let plan = withoutToe(try plan(n))
        XCTAssertEqual(plan.raw.response?.name, n.uniqueCameraModel)
        let transform = try RawColor(n).transform(plan.raw)
        let matrix = RawMatrix(rows: 3, columns: 3, values: transform.cameraToProPhoto)
        let chart = ReferenceImage(width: patches.count, height: 1) { x, _ in matrix * patches[x].0 }
        let output = ReferenceRenderer.renderLinear(plan, developed: chart, width: chart.width, height: chart.height)
        var error = 0.0
        for (x, patch) in patches.enumerated() {
            for (value, target) in zip(output[x, 0], patch.1) {
                XCTAssertEqual(value, target, accuracy: 0.017, "patch \(x)")
                error += abs(value - target)
            }
        }
        XCTAssertLessThan(error / Double(3 * patches.count), meanTolerance, n.uniqueCameraModel)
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

    func testCameraNamesAndProfileOverrides() throws {
        var n = try negative()
        n.make = "Other"
        XCTAssertNil(CameraResponse.Capture(n))
        n.uniqueCameraModel = "Hasselblad 39-Coated"
        XCTAssertNil(CameraResponse.Capture(n))
        n.uniqueCameraModel = "Google Pixel"
        XCTAssertNil(CameraResponse.Capture(n))
        n.make = "Phase One"
        n.uniqueCameraModel = "Phase One P20+"
        XCTAssertNotNil(CameraResponse.Capture(n))
        n.uniqueCameraModel = "Phase One P20++"
        XCTAssertNil(CameraResponse.Capture(n))
        n.uniqueCameraModel = "Nikon Z 6"
        XCTAssertNotNil(CameraResponse.Capture(n))
        n.profile.baselineExposureOffset = 0.25
        XCTAssertNil(CameraResponse.Capture(n))
        n.profile.baselineExposureOffset = 0
        n.make = "Apple"
        XCTAssertNil(CameraResponse.Capture(n))
    }

    func testOtherCamerasLowerTheirDarkestTonesAndTaperTheirShadowLift() throws {
        func tone(_ plan: RenderPlan) -> RenderPlan.ToneCurve? {
            plan.stages.lazy.compactMap { if case .toneCurve(let tone) = $0 { tone } else { nil } }.first
        }
        func adaptive(_ plan: RenderPlan) -> RenderPlan.AdaptiveTone? {
            plan.stages.lazy.compactMap { if case .adaptiveTone(let tone) = $0 { tone } else { nil } }.first
        }
        let phone = try negative()
        var library = phone
        library.make = "Canon"
        library.uniqueCameraModel = "Canon EOS 5D Mark IV"
        library.asShotNeutral = [0.45772410, 1, 0.81032237]
        var matrix = phone
        matrix.make = "Other"
        matrix.uniqueCameraModel = "Unlisted phone"

        XCTAssertNil(tone(try plan(phone))?.toe)
        let measured = try XCTUnwrap(tone(try plan(library))?.toe)
        XCTAssertTrue(measured.encoded)
        XCTAssertNil(measured.fixed)
        XCTAssertEqual(measured.weight, 1)
        let unprofiled = try XCTUnwrap(tone(try plan(matrix))?.toe)
        XCTAssertFalse(unprofiled.encoded)
        XCTAssertTrue(tone(try plan(matrix))?.measuresLevels == true)
        // Positive Dehaze already darkens these tones; negative Dehaze keeps a fixed toe on measured cameras.
        XCTAssertEqual(tone(try plan(library, settings: ["Dehaze": 25]))?.toe?.weight ?? -1, 0.5, accuracy: 1e-12)
        XCTAssertEqual(tone(try plan(matrix, settings: ["Dehaze": 60]))?.toe?.weight, 0)
        XCTAssertEqual(tone(try plan(library, settings: ["Dehaze": -40]))?.toe?.fixed, 1)
        XCTAssertNil(tone(try plan(matrix, settings: ["Dehaze": -40]))?.toe?.fixed)
        XCTAssertNil(tone(try plan(library, settings: ["ConvertToGrayscale": true]))?.toe)

        // Only these two paths taper the upper part of a shadow lift.
        XCTAssertEqual(adaptive(try plan(phone, settings: ["Shadows2012": 100]))?.shadowTaper, 0)
        XCTAssertEqual(adaptive(try plan(library, settings: ["Shadows2012": 100]))?.shadowTaper ?? 0, 0.3, accuracy: 1e-12)
        XCTAssertEqual(adaptive(try plan(matrix, settings: ["Shadows2012": 100]))?.shadowTaper ?? 0, 0.3, accuracy: 1e-12)
    }

    func testToeLowersDarkTonesByTheFramesDarkestPercent() {
        let matrix = RenderPlan.Toe.matrix(dehaze: 0)
        let library = RenderPlan.Toe.library(dehaze: 0)
        func p1(_ q: Double) -> Double { FittedModel.srgbEncode(exp2(q)) }
        XCTAssertEqual(matrix.amplitude(p1: p1(-8)), 1.5, accuracy: 1e-9)
        XCTAssertEqual(matrix.amplitude(p1: p1(-4)), 2.7, accuracy: 1e-9)
        XCTAssertEqual(library.amplitude(p1: p1(-8)), 3.5, accuracy: 1e-9)
        XCTAssertEqual(library.amplitude(p1: p1(-12)), 0)
        XCTAssertEqual(library.amplitude(p1: p1(0)), 5)
        XCTAssertEqual(matrix.amplitude(p1: nil), 0)
        XCTAssertEqual(matrix.amplitude(p1: 0), 0)
        XCTAssertEqual(RenderPlan.Toe.library(dehaze: -30).amplitude(p1: nil), 1)

        func lightness(_ y: Double) -> Double { y > 216.0 / 24389 ? 116 * cbrt(y) - 16 : y * 24389 / 27 }
        func y(_ l: Double) -> Double { l > 8 ? pow((l + 16) / 116, 3) : l * 27 / 24389 }
        // Black and white stay where they are; L* 15 moves by the offset there.
        for toe in [matrix, library] {
            XCTAssertEqual(toe.level(0, amplitude: 2), 0)
            XCTAssertEqual(toe.level(1, amplitude: 2), 1, accuracy: 1e-12)
            XCTAssertEqual(toe.level(1.5, amplitude: 2), 1.5, accuracy: 1e-12)
        }
        XCTAssertEqual(lightness(matrix.level(y(15), amplitude: 2)), 15 - 2 * 0.787, accuracy: 1e-9)
        XCTAssertEqual(lightness(matrix.level(y(35), amplitude: 1)), 35 - 0.535, accuracy: 1e-9)
        var previous = -1.0
        for i in 0...400 {
            let value = matrix.level(Double(i) / 400, amplitude: 5)
            XCTAssertGreaterThanOrEqual(value, previous)
            previous = value
        }
        // Neutrals stay neutral, the channel order holds, and amplitude 0 changes nothing.
        for toe in [matrix, library] {
            let grey = toe.apply([0.02, 0.02, 0.02], amplitude: 2)
            XCTAssertEqual(grey[0], grey[1])
            XCTAssertEqual(grey[1], grey[2])
            XCTAssertLessThan(grey[0], 0.02)
            let colour = toe.apply([0.04, 0.02, 0.01], amplitude: 2)
            XCTAssertGreaterThan(colour[0], colour[1])
            XCTAssertGreaterThan(colour[1], colour[2])
            XCTAssertEqual(toe.apply([0.04, 0.02, 0.01], amplitude: 0), [0.04, 0.02, 0.01])
        }
    }

    func testMatrixToneRequiresAnUnprofiledMosaicDNG() throws {
        var n = try negative()
        n.make = "Other"
        n.uniqueCameraModel = "Unlisted phone"
        XCTAssertTrue(try RawDeveloper.layout(n).facts.usesMatrixTone)
        n.make = ""
        XCTAssertTrue(try RawDeveloper.layout(n).facts.usesMatrixTone)
        n.profile.name = "Embedded"
        XCTAssertTrue(try RawDeveloper.layout(n).facts.usesMatrixTone)
        var invalid = n
        invalid.asShotNeutral = [1, 0, 1]
        XCTAssertFalse(CameraResponse.unlistedDNG(invalid))
        invalid.asShotNeutral = nil
        XCTAssertFalse(CameraResponse.unlistedDNG(invalid))
        invalid = n
        invalid.cfa = nil
        XCTAssertFalse(CameraResponse.unlistedDNG(invalid))
        for change: (inout RawNegative) -> Void in [
            { $0.dngVersion = [] }, { $0.make = "Apple" }, { $0.uniqueCameraModel = "" },
            { $0.uniqueCameraModel = self.cameraName },
            { $0.uniqueCameraModel = "Nikon Z 6" }, { $0.uniqueCameraModel = "Google Pixel 7 Pro" },
            { $0.profile.name = "Adobe Standard" }, { $0.profile.lookTable = [1] },
            { $0.profile.defaultBlackRender = 1 }, { $0.profile.toneCurve = [0, 0, 1] },
            { $0.profile.baselineExposureOffset = 0.5 }, { $0.profile.hueSatMaps = [[1]] },
        ] {
            var other = n
            change(&other)
            XCTAssertFalse(try RawDeveloper.layout(other).facts.usesMatrixTone)
        }
    }

    /// An independent matrix and colour patches from a second synthetic DNG,
    /// with the Embedded profile in Lightroom. Both columns are linear ProPhoto.
    func testMatrixToneAgainstLightroom() throws {
        var n = try negative()
        n.make = "Other"
        n.uniqueCameraModel = "Unlisted phone"
        let render = try plan(n)
        guard render.stages.count == 2, case .profile(let profile) = render.stages.first,
              case .toneCurve(let tone) = render.stages.last else { return XCTFail("Expected profile and tone only") }
        XCTAssertTrue(profile.maps.isEmpty)
        XCTAssertEqual(profile.blackFloorWeight, 1)
        XCTAssertNil(tone.greenKnee)
        XCTAssertEqual(tone.curve.evaluate(0), 0)
        XCTAssertGreaterThan(tone.curve.evaluate(2), tone.curve.evaluate(1))
        let values = tone.curve.values
        XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
        let samples: [([Double], [Double])] = [
            ([0.000904, 0.001987, 0.000287], [0.000381, 0.001185, 0.000024]),
            ([0.003546, 0.003538, 0.003544], [0.002328, 0.002328, 0.002311]),
            ([0.015335, 0.015671, 0.013283], [0.012626, 0.012990, 0.010293]),
            ([0.069702, 0.069641, 0.069702], [0.114684, 0.114537, 0.114757]),
            ([0.138550, 0.138672, 0.138550], [0.286050, 0.285530, 0.286160]),
            ([0.222290, 0.250732, 0.231323], [0.466631, 0.515569, 0.482371]),
            ([0.726074, 0.726562, 0.726074], [0.877455, 0.877273, 0.877507]),
        ]
        let chart = ReferenceImage(width: samples.count, height: 1) { x, _ in samples[x].0 }
        let output = ReferenceRenderer.renderLinear(withoutToe(render), developed: chart, width: chart.width, height: 1)
        for (x, sample) in samples.enumerated() {
            for c in 0..<3 {
                let expected = sample.1[c]
                XCTAssertEqual(output[x, 0][c], expected, accuracy: 0.00008 + 0.01 * expected)
            }
        }
        let adjusted = try plan(n, settings: ["Exposure2012": -1, "Shadows2012": 30])
        guard adjusted.stages.count == 4, case .exposure(let edit) = adjusted.stages.first,
              case .adaptiveTone(let adaptive) = adjusted.stages[2] else { return XCTFail("Expected exposure and shadow recovery") }
        XCTAssertEqual(edit.gain, 0.5)
        XCTAssertEqual(adaptive.shadowExposureEV, -1)
    }

    func testLibraryRejectsWrongIndexEvenAfterCacheHit() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let bytes = try Data(contentsOf: root.appendingPathComponent("Sources/OscuruCore/CameraLibrary.bin"),
                             options: .alwaysMapped)
        let size = Int(bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        let first = 4 + size
        var info = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: bytes[4..<first], format: nil) as? [String: Any])
        let index = try XCTUnwrap(info["index"] as? [String: [Int]])
        let span = try XCTUnwrap(index["nikonz6"])
        let record = bytes[(first + span[0])..<(first + span[0] + span[1])]
        info["index"] = ["nikonz6": [0, span[1]], "wrong": [0, span[1]], "pastend": [Int.max, 1]]
        let header = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        var length = UInt32(header.count).littleEndian
        var data = withUnsafeBytes(of: &length) { Data($0) }
        data.append(header)
        data.append(record)
        let library = try CameraResponse.Library(data)
        XCTAssertNil(library.camera(named: "wrong"))
        XCTAssertNotNil(library.camera(named: "Nikon Z 6"))
        XCTAssertNil(library.camera(named: "wrong"))
        XCTAssertNil(library.camera(named: "pastend"))
        data.removeLast()
        XCTAssertNil(try CameraResponse.Library(data).camera(named: "Nikon Z 6"))
        XCTAssertThrowsError(try CameraResponse.Library(Data([0xff, 0xff, 0xff, 0xff])))
    }

    func testPackedMapsRejectBadWidthsAndTruncation() throws {
        func decode(_ payload: Data) throws -> CameraResponse.Map {
            let map: [String: Any] = ["hues": 90, "saturations": 30, "values": 1,
                                      "encoded": false, "packed": payload]
            let data = try PropertyListSerialization.data(fromPropertyList: map, format: .binary, options: 0)
            return try PropertyListDecoder().decode(CameraResponse.Map.self, from: data)
        }
        // Width zero in every group encodes a neutral map with no payload.
        var data = Data(repeating: 0, count: 254)
        XCTAssertEqual(try decode(data).entries.count, 8100)
        XCTAssertThrowsError(try decode(data.dropLast()))
        XCTAssertThrowsError(try decode(data + Data([1])))
        data[0] = 15
        XCTAssertThrowsError(try decode(data))
    }

    /// Two Lightroom Classic exports of a neutral 1024 × 768 Bayer chart with the
    /// same lens coefficients. Invert each profile's zero-vignette ramp to get
    /// the linear gain at three held-out patch centres. All three are inside the corner.
    func testRadialGainAgainstLightroom() throws {
        let k = [2.2471700637, -5.6995921826, 20.5382293455, -27.6591365783, 12.8413840635]
        let op = TestOpcodes.fixVignetteRadial(k, centre: (0.4948704886, 0.5056305607))
        var n = try negative()
        n.opcodes3 = try RawOpcode.list(TestOpcodes.list([op]))
        for (camera, expected) in [
            ("iPhone10,1 back camera", [1.080616, 1.301034, 1.918219]),
            ("iPhone14,3 back camera", [1.122265, 1.455337, 2.388778]),
        ] {
            n.uniqueCameraModel = camera
            let list = n.lensOpcodes
            guard case let .fixVignetteRadial(coefficients, centre) = list[0].operation else {
                return XCTFail("Missing radial correction")
            }
            let gain = RawOpcode.vignetteGains(coefficients, centre: centre, bounds: (1024, 768))
            for ((x, y), target) in zip([(37, 32), (39, 43), (60, 5)], expected) {
                XCTAssertEqual(gain(Double(16 * x) + 7.5, Double(16 * y) + 7.5), target, accuracy: 0.0005, camera)
            }
        }
    }

    func testOnlyTheMeasuredRadialCorrectionChanges() throws {
        var n = try negative()
        n.uniqueCameraModel = "iPhone10,1 back camera"
        let strong = TestOpcodes.fixVignetteRadial([2.5], centre: (0.5, 0.5))
        let weak = TestOpcodes.fixVignetteRadial([1.25], centre: (0.5, 0.5))
        for ops in [[weak], [strong, weak]] {
            n.opcodes3 = try RawOpcode.list(TestOpcodes.list(ops))
            XCTAssertEqual(n.lensOpcodes, n.opcodes3)
        }
        n.opcodes3 = try RawOpcode.list(TestOpcodes.list([strong]))
        let expected = TestOpcodes.fixVignetteRadial([1.5], centre: (0.5, 0.5))
        XCTAssertEqual(n.lensOpcodes, try RawOpcode.list(TestOpcodes.list([expected])))
        n.make = "Other"
        XCTAssertEqual(n.lensOpcodes, n.opcodes3)
        n.make = "Apple"
        n.cfa = nil
        XCTAssertEqual(n.lensOpcodes, n.opcodes3)
    }

    func testAllCameraMapsPreserveNeutralsHeadroomAndHueWrap() throws {
        XCTAssertTrue(CameraResponse.iPhones.keys.contains(cameraName))
        let external = try XCTUnwrap(CameraResponse.library)
        XCTAssertEqual(external.names.count, 1266)
        for camera in Array(CameraResponse.iPhones.keys) + external.names.sorted() {
            let response = CameraResponse(name: camera, x: 0.3457, y: 0.3585)
            let data = try XCTUnwrap(response.camera, camera)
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
