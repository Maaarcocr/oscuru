import Foundation
import XCTest

@testable import OscuruCore
import RawTestFiles

/// The file's own lens warp, split between stage 1 and the geometry stage, must give what applying
/// the file's warp directly gives (as the DNG SDK does: each colour from where its own warp says).
final class LensCorrectionTests: XCTestCase {
    static let width = 160, height = 120
    static let crop = (x: 6, y: 4, width: 148, height: 110)

    /// Smooth light, different in each colour so that a colour out of place shows.
    static func light(_ x: Int, _ y: Int) -> SIMD3<Double> {
        let u = Double(x), v = Double(y)
        return SIMD3(
            0.35 + 0.15 * sin(u / 7.1 + v / 11.3) + 0.05 * cos(v / 5.3),
            0.40 + 0.15 * sin(u / 9.7 - v / 6.1) + 0.05 * cos(u / 4.9),
            0.30 + 0.12 * cos(u / 6.3 + v / 8.9) + 0.05 * sin(v / 4.7))
    }

    func raw(_ opcodes: [TestOpcodes.Opcode]?, orientation: Int = 1) -> TestRaw {
        let w = Self.width, h = Self.height
        var raw = TestRaw(width: w, height: h, samples: TestRaw.planes(width: w, height: h, light: Self.light), planes: 3, white: 65535)
        raw.orientation = orientation
        raw.defaultCrop = Self.crop
        raw.opcodeList3 = opcodes.map(TestOpcodes.list)
        return raw
    }

    /// The developed picture with the file's warp applied directly: each upright pixel takes colour c
    /// from where c's own warp says, in the picture developed without it (in camera colours, so that
    /// each colour moves on its own), times `gain` at its place.
    func direct(_ warp: LensWarp, orientation: Int, gain: ((Double, Double) -> Double)? = nil) throws -> ReferenceImage {
        let plain = try RawDeveloper(data: raw(nil, orientation: orientation).data())
        let settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let developed = try plain.develop(settings)
        let t = try plain.color.transform(settings)
        let exposure = pow(2, plain.negative.baselineExposure)
        let m = (0..<9).map { t.cameraToProPhoto[$0] * t.cameraWhite[$0 % 3] * exposure }
        let inverse = try XCTUnwrap(Self.inverse(m))
        let camera = ReferenceImage(width: developed.width, height: developed.height) { x, y in
            let p = developed[x, y]
            return (0..<3).map { r in (0..<3).reduce(0) { $0 + inverse[r * 3 + $1] * p[$1] } }
        }
        let crop = Self.crop
        let o = LensCorrection.orientation(orientation, width: Double(crop.width), height: Double(crop.height))
        return ReferenceImage(width: developed.width, height: developed.height) { i, j in
            // Upright pixel centre → the stored crop → the active area's pixel indices.
            let ux = Double(i) + 0.5, uy = Double(j) + 0.5
            let sx = o.m[0] * ux + o.m[1] * uy + o.offset.x, sy = o.m[2] * ux + o.m[3] * uy + o.offset.y
            let ax = sx - 0.5 + Double(crop.x), ay = sy - 0.5 + Double(crop.y)
            var cam = [0.0, 0.0, 0.0]
            for c in 0..<3 {
                let s = warp.source(ax, ay, plane: c, width: Self.width, height: Self.height)
                // Back to upright pixel indices.
                let dx = s.x - Double(crop.x) + 0.5 - o.offset.x, dy = s.y - Double(crop.y) + 0.5 - o.offset.y
                let px = o.m[0] * dx + o.m[2] * dy - 0.5, py = o.m[1] * dx + o.m[3] * dy - 0.5
                cam[c] = ReferenceRenderer.catmullRom(camera, px, py)[c] * (gain?(ax, ay) ?? 1)
            }
            return (0..<3).map { r in (0..<3).reduce(0) { $0 + m[r * 3 + $1] * cam[$1] } }
        }
    }

    /// Stage 1 with lens corrections on, then the geometry stage with the warp stage 1 reports.
    func split(_ opcodes: [TestOpcodes.Opcode], orientation: Int) throws -> (ReferenceImage, RawDeveloper) {
        let developer = try RawDeveloper(data: raw(opcodes, orientation: orientation).data())
        let developed = try developer.develop(RenderPlan.RawDevelopment(whiteBalance: .asShot))
        let geometry = RenderPlan.Geometry(
            outputAspect: Double(developed.width) / Double(developed.height), homography: [1, 0, 0, 0, 1, 0, 0, 0, 1], lens: developer.facts.lens)
        return (ReferenceRenderer.resample(developed, geometry: geometry, width: developed.width, height: developed.height), developer)
    }

    /// The largest difference inside a margin.
    func difference(_ a: ReferenceImage, _ b: ReferenceImage, margin: Int) -> Double {
        var worst = 0.0
        for y in margin..<(a.height - margin) {
            for x in margin..<(a.width - margin) {
                let p = a[x, y], q = b[x, y]
                for c in 0..<3 { worst = max(worst, abs(p[c] - q[c])) }
            }
        }
        return worst
    }

    func testOneWarpForEveryColourGoesToTheGeometryStage() throws {
        let opcode = TestOpcodes.warpRectilinear([(radial: [1.01, -0.06, 0.015, -0.002], tangential: [0.002, -0.0015])], centre: (0.53, 0.46))
        let warp = try XCTUnwrap(RawOpcode.list(TestOpcodes.list([opcode])).first?.warp)
        for orientation in 1...8 {
            let (split, developer) = try split([opcode], orientation: orientation)
            XCTAssertNotNil(developer.facts.lens, "orientation \(orientation)")
            // Nothing left for stage 1: one resampling, the same as the direct one to float precision.
            XCTAssertEqual(developer.lens?.residual, [false, false, false])
            let error = difference(split, try direct(warp, orientation: orientation), margin: 4)
            XCTAssertLessThan(error, 1e-6, "orientation \(orientation)")
        }
    }

    func testEachColoursOwnWarpIsFinishedHere() throws {
        // Red drawn 0.3% larger than green, blue 0.25% smaller with a little of its own curvature:
        // lateral chromatic aberration of about a third of a pixel at the corners. Two resamplings
        // where the direct way has one, on smooth light: within 1e-4.
        let opcode = TestOpcodes.warpRectilinear(
            [
                (radial: [1.003, -0.04, 0.01, 0], tangential: [0.001, 0]), (radial: [1, -0.04, 0.01, 0], tangential: [0.001, 0]),
                (radial: [0.9975, -0.038, 0.01, 0], tangential: [0.001, 0]),
            ], centre: (0.5, 0.5))
        let warp = try XCTUnwrap(RawOpcode.list(TestOpcodes.list([opcode])).first?.warp)
        for orientation in [1, 6] {
            let (split, developer) = try split([opcode], orientation: orientation)
            XCTAssertEqual(developer.lens?.residual, [true, false, true])
            let error = difference(split, try direct(warp, orientation: orientation), margin: 6)
            XCTAssertLessThan(error, 1e-4, "orientation \(orientation)")
        }
    }

    func testNewerWarpsTakeTheClosestRectilinearAndFinishHere() throws {
        let warps: [TestOpcodes.Opcode] = [
            // Odd powers of the radius and orders past r⁶, which no WarpRectilinear says, and the
            // division model; then a fisheye.
            TestOpcodes.warpRectilinear2(
                [(radial: [1, 0.03, -0.12, 0.06, 0, 0, 0, 0, -0.05], tangential: [0.0005, 0.001], valid: (0, 1))], centre: (0.48, 0.52), reciprocal: true),
            TestOpcodes.warpFisheye([[1, -0.15, 0.03, 0]], centre: (0.5, 0.5)),
        ]
        for opcode in warps {
            let warp = try XCTUnwrap(RawOpcode.list(TestOpcodes.list([opcode])).first?.warp)
            let (split, developer) = try split([opcode], orientation: 8)
            XCTAssertNotNil(developer.facts.lens)
            XCTAssertEqual(developer.lens?.residual, [true, true, true])
            let exact = try direct(warp, orientation: 8)
            let error = difference(split, exact, margin: 8)
            // The closest WarpRectilinear alone falls visibly short; finished here, it doesn't.
            let geometry = RenderPlan.Geometry(outputAspect: 1, homography: [1, 0, 0, 0, 1, 0, 0, 0, 1], lens: developer.facts.lens)
            let plain = try RawDeveloper(data: raw(nil, orientation: 8).data()).develop(RenderPlan.RawDevelopment(whiteBalance: .asShot))
            let shortfall = difference(ReferenceRenderer.resample(plain, geometry: geometry, width: plain.width, height: plain.height), exact, margin: 8)
            XCTAssertLessThan(error, 2e-5, "opcode \(opcode.id)")
            XCTAssertGreaterThan(shortfall, 20 * error, "opcode \(opcode.id)")
        }
    }

    func testGainsAfterTheWarpBelongToTheCorrectedPicture() throws {
        let warpOpcode = TestOpcodes.warpRectilinear([(radial: [1, -0.08, 0.02, 0], tangential: [0, 0])], centre: (0.5, 0.5))
        let k = [-0.4, 0.1, 0, 0, 0]
        let vignette = TestOpcodes.fixVignetteRadial(k, centre: (0.5, 0.5))
        let warp = try XCTUnwrap(RawOpcode.list(TestOpcodes.list([warpOpcode])).first?.warp)
        let gain = RawOpcode.vignetteGains(k, centre: (0.5, 0.5), bounds: (Self.width, Self.height))
        let (split, _) = try split([warpOpcode, vignette], orientation: 1)
        let error = difference(split, try direct(warp, orientation: 1, gain: gain), margin: 6)
        XCTAssertLessThan(error, 2e-5)
    }

    /// As Lightroom does (measured on iPhone DNGs): the file's own vignetting applies in full with
    /// the lens profile on or off and at any vignetting scale, optional or not.
    func testTheFilesOwnVignettingAppliesInFullWhateverTheLensSettings() throws {
        var radial = TestOpcodes.fixVignetteRadial([0.3, -0.1], centre: (0.45, 0.55))
        radial.optional = true
        for opcodes in [[radial], [TestOpcodes.fixVignetteRadial([0.2], centre: (0.5, 0.5))]] {
            let file = try RawDeveloper(data: raw(opcodes).data())
            var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
            let applied = try file.develop(settings)
            XCTAssertNotEqual(applied, try RawDeveloper(data: raw(nil).data()).develop(settings))
            settings.lensProfileEnable = false
            XCTAssertEqual(try file.develop(settings), applied, "lens profile off")
            settings.lensProfileEnable = true
            for scale in [0.0, 200] {
                settings.lensProfileVignettingScale = scale
                XCTAssertEqual(try file.develop(settings), applied, "vignetting scale \(scale)")
            }
        }
    }

    func testLensCorrectionsOffLeaveTheWarp() throws {
        let opcode = TestOpcodes.warpRectilinear([(radial: [1.003, -0.04, 0, 0], tangential: [0, 0]), (radial: [1, -0.04, 0, 0], tangential: [0, 0])], centre: (0.5, 0.5))
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.lensProfileEnable = false
        let off = try RawDeveloper(data: raw([opcode]).data()).develop(settings)
        let plain = try RawDeveloper(data: raw(nil).data()).develop(settings)
        XCTAssertEqual(off, plain)
    }

    func testAWarpThatMovesNothingIsNoWarp() throws {
        let opcode = TestOpcodes.warpRectilinear([(radial: [1, 0, 0, 0], tangential: [0, 0])], centre: (0.5, 0.5))
        let developer = try RawDeveloper(data: raw([opcode]).data())
        XCTAssertNil(developer.lens)
        XCTAssertNil(developer.facts.lens)
    }

    static func inverse(_ m: [Double]) -> [Double]? {
        let det = m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6])
        guard abs(det) > 1e-12 else { return nil }
        return [
            (m[4] * m[8] - m[5] * m[7]) / det, (m[2] * m[7] - m[1] * m[8]) / det, (m[1] * m[5] - m[2] * m[4]) / det,
            (m[5] * m[6] - m[3] * m[8]) / det, (m[0] * m[8] - m[2] * m[6]) / det, (m[2] * m[3] - m[0] * m[5]) / det,
            (m[3] * m[7] - m[4] * m[6]) / det, (m[1] * m[6] - m[0] * m[7]) / det, (m[0] * m[4] - m[1] * m[3]) / det,
        ]
    }
}
