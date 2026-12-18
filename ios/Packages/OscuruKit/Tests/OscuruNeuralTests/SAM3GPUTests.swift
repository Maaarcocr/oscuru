import FinderReference
import Foundation
import OscuruCore
import OscuruONNX
import XCTest

@testable import OscuruNeural

/// SAM 3.1's image pass on the graphics processor against its exact maths, and its masks on the
/// reference photos against the ONNX files' own scores.
final class SAM3GPUTests: XCTestCase {
    /// Where scripts/fetch-models.sh puts SAM 3.1's files: ios/Models/SAM3 on macOS (the app's
    /// bundle), ios/ModelSources/onnx/sam3 elsewhere.
    static let models: URL = {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let bundled = ios.appendingPathComponent("Models/SAM3")
        return FileManager.default.fileExists(atPath: bundled.appendingPathComponent("image.onnx").path)
            ? bundled : ios.appendingPathComponent("ModelSources/onnx/sam3")
    }()

    static let library = ProcessInfo.processInfo.environment["OSCURU_ONNXRUNTIME"]
        ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Vendor/onnxruntime/libonnxruntime.\(libraryExtension)").path

    #if canImport(Darwin)
        static let libraryExtension = "dylib"
    #else
        static let libraryExtension = "so"
    #endif

    static var image: URL { models.appendingPathComponent("image.onnx") }

    func pass(_ arithmetic: SAM3GPUImagePass.Arithmetic) throws -> SAM3GPUImagePass {
        guard FileManager.default.fileExists(atPath: Self.image.path) else { throw XCTSkip("SAM 3.1 has not been fetched (scripts/fetch-models.sh)") }
        return SAM3GPUImagePass(model: Self.image, arithmetic: arithmetic)
    }

    /// The fixture's picture (Fixtures/sam31-synthetic.bin was made from it): three planes of
    /// smooth stripes, in the model's −1 ... 1.
    static func synthetic(side: Int = 672) -> [Float] {
        var pixels = [Float](repeating: 0, count: 3 * side * side)
        for c in 0..<3 {
            for y in 0..<side {
                for x in 0..<side {
                    let (cd, yd, xd) = (Double(c), Double(y), Double(x))
                    let value = 0.9 * sin(0.031 * xd * (cd + 1) + 0.017 * yd) * cos(0.023 * yd * (3 - cd) - 0.011 * xd) + 0.25 * sin(0.0007 * xd * yd)
                    pixels[(c * side + y) * side + x] = Float(min(1, max(-1, value)))
                }
            }
        }
        return pixels
    }

    /// The six feature levels against the exact maths of image.onnx (worked out in numpy from its
    /// own weights, which ONNX Runtime matches to 2e-5 when it computes in floats), 2048 values of
    /// each: in 32-bit floats within 1e-4 of their size, root mean square, and 2e-3 at worst.
    func testTheFeaturesFollowTheModelsMaths() throws {
        try features(.float32, rootMeanSquare: 1e-4, worst: 2e-3)
    }

    /// The same with 16-bit matmuls: within 1e-2 root mean square (2-6e-3 on lavapipe, as numpy's
    /// model of it), and 0.1 at worst (4e-2). ONNX Runtime's own CPU run is 3-8e-2 from the exact
    /// maths, root mean square.
    func testTheFeaturesInHalfFloatsStayClose() throws {
        try features(.float16, rootMeanSquare: 1e-2, worst: 0.1)
    }

    func features(_ arithmetic: SAM3GPUImagePass.Arithmetic, rootMeanSquare: Double, worst limit: Double) throws {
        let pass = try pass(arithmetic)
        let outputs = try pass.run(pixels: Self.synthetic(), side: 672)
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "sam31-synthetic", withExtension: "bin", subdirectory: "Fixtures")))
        let samples = 2048
        let expected: [Float] = fixture.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        XCTAssertEqual(expected.count, 6 * samples)
        for (level, (name, output)) in zip(["d0", "d1", "d2", "t0", "t1", "t2"], outputs).enumerated() {
            var squares = 0.0
            var size = 0.0
            var worst = 0.0
            var top = 0.0
            for sample in 0..<samples {
                let index = Int((UInt64(sample) &* 2_654_435_761) % UInt64(output.values.count))
                let want = Double(expected[level * samples + sample])
                let got = Double(output.values[index])
                squares += (got - want) * (got - want)
                size += want * want
                worst = max(worst, abs(got - want))
                top = max(top, abs(want))
            }
            let relative = (squares / size).squareRoot()
            print("\(name) \(output.shape): \(String(format: "%.2e", relative)) of its size (root mean square), \(String(format: "%.2e", worst / top)) at worst")
            XCTAssertLessThan(relative, rootMeanSquare, name)
            XCTAssertLessThan(worst / top, limit, name)
        }
        print("\(try pass.device()), \(arithmetic.rawValue)")
    }

    /// How long each step takes on this device, in each arithmetic (and, for comparison, with wgpu's
    /// runtime checks). Only with OSCURU_SAM3_GPU set: minutes on a processor's software Vulkan.
    func testTheStepTimes() throws {
        guard ProcessInfo.processInfo.environment["OSCURU_SAM3_GPU"] != nil else { throw XCTSkip("set OSCURU_SAM3_GPU to time SAM 3.1 on the GPU") }
        for arithmetic in SAM3GPUImagePass.Arithmetic.allCases {
            let pass = try pass(arithmetic)
            print(try pass.profile(rounds: 3))
            pass.letGo()
        }
    }

    /// Every reference photo, scored, held to what the ONNX files score, in each arithmetic. Slow on
    /// a processor's software Vulkan, so only with OSCURU_SAM3_GPU set (the Masks workflow, on a Mac).
    func testTheReferencePhotos() throws {
        try referencePhotos(.float32)
    }

    func testTheReferencePhotosInHalfFloats() throws {
        try referencePhotos(.float16)
    }

    func referencePhotos(_ arithmetic: SAM3GPUImagePass.Arithmetic) throws {
        guard ProcessInfo.processInfo.environment["OSCURU_SAM3_GPU"] != nil else { throw XCTSkip("set OSCURU_SAM3_GPU to score SAM 3.1 on the GPU") }
        let pass = try pass(arithmetic)
        guard FileManager.default.fileExists(atPath: Self.library) else { throw XCTSkip("ONNX Runtime has not been fetched (scripts/fetch-webgpu.sh)") }
        let finder = try SAM3Finder(models: Self.models, library: Self.library, accelerator: pass)
        let report = try FinderReference.score(finder)
        print("SAM 3.1 on the GPU, \(arithmetic.rawValue):\n\(report.described)")
        let exported: [FinderReference.Kind: (iou: Double, mistakes: Int)] = [.subject: (0.901, 0), .people: (0.844, 1), .sky: (0.893, 3), .object: (0.837, 0)]
        for kind in FinderReference.Kind.allCases {
            let scores = report.scores(kind)
            let onnx = try XCTUnwrap(exported[kind])
            XCTAssertGreaterThanOrEqual(scores.iou, onnx.iou - 0.005, "\(kind): \(scores.described)")
            XCTAssertLessThanOrEqual(scores.missed + scores.falseFinds, onnx.mistakes + 1, "\(kind): \(scores.described)")
        }
        print(try pass.profile())
    }
}
