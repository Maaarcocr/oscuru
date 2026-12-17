#if canImport(CoreML)
    import CoreML
    import FinderReference
    import Foundation
    import OscuruCore
    import XCTest

    @testable import OscuruONNX

    /// SAM 3.1 with its image pass on Core ML (`SAM3CoreMLImagePass`, what the iPhone's Neural Engine
    /// runs) and the rest on ONNX Runtime, on the reference photos, held to what the ONNX files score:
    /// the Core ML model is a conversion of the same weights, so it must find the same masks. It takes
    /// minutes, so it runs with OSCURU_SAM3_COREML set (the Masks workflow).
    final class SAM3CoreMLTests: XCTestCase {
        /// ios/Models, where scripts/fetch-models.sh puts the app's models on macOS.
        static let models = ONNXFinderTests.models.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Models")

        func testTheCoreMLImagePassOnTheReferencePhotos() async throws {
            guard ProcessInfo.processInfo.environment["OSCURU_SAM3_COREML"] != nil else { throw XCTSkip("set OSCURU_SAM3_COREML to score SAM 3.1 on Core ML") }
            let files = Self.models.appendingPathComponent("SAM3")
            let compiled = Self.models.appendingPathComponent("SAM3ImagePass.mlmodelc")
            guard SAM3Finder.hasModels(in: files), FileManager.default.fileExists(atPath: compiled.path) else {
                throw XCTSkip("SAM 3.1 has not been fetched (scripts/fetch-models.sh)")
            }
            let finder = try SAM3Finder(models: files, library: ONNXFinderTests.library, imagePass: SAM3CoreMLImagePass(compiled: compiled))
            let report = try FinderReference.score(finder)
            print(report.described)
            for kind in FinderReference.Kind.allCases {
                let scores = report.scores(kind)
                let exported = try XCTUnwrap(SAM3FinderTests.exported[kind])
                XCTAssertGreaterThanOrEqual(scores.iou, exported.iou - 0.02, "\(kind): \(scores.described)")
                XCTAssertLessThanOrEqual(scores.missed + scores.falseFinds, exported.mistakes + 1, "\(kind): \(scores.described)")
            }
            print(finder.speedTest(picture: FinderPicture(width: 1024, height: 768, rgb: [UInt8](repeating: 128, count: 1024 * 768 * 3))))
            // Where each step would run here (the CI Mac has no Neural Engine): every step is on some chip.
            let plan = try await SAM3CoreMLImagePass.computePlan(compiled: compiled, units: .all)
            print(plan)
            XCTAssertTrue(plan.contains("steps"), plan)
        }
    }
#endif
