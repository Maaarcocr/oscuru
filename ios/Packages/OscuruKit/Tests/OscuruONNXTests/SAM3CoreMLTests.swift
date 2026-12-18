#if canImport(CoreML)
    import CoreML
    import FinderReference
    import Foundation
    import OscuruCore
    import XCTest

    @testable import OscuruONNX

    /// SAM 3.1 with its image pass and detector on Core ML (`SAM3CoreML`, what the iPhone's graphics
    /// chip runs) and taps on ONNX Runtime, on the reference photos, held to what the ONNX files
    /// score: the Core ML models are conversions of the same weights, so they must find the same masks. It takes
    /// minutes, so it runs with OSCURU_SAM3_COREML set (the Masks workflow).
    final class SAM3CoreMLTests: XCTestCase {
        /// ios/Models, where scripts/fetch-models.sh puts the app's models on macOS.
        static let models = ONNXFinderTests.models.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Models")

        /// Not async: the scoring runs on the test's own thread, with its full stack, rather than on
        /// one of Swift concurrency's threads (much smaller stacks, under Core ML and ONNX Runtime).
        func testTheCoreMLImagePassOnTheReferencePhotos() throws {
            guard ProcessInfo.processInfo.environment["OSCURU_SAM3_COREML"] != nil else { throw XCTSkip("set OSCURU_SAM3_COREML to score SAM 3.1 on Core ML") }
            let files = Self.models.appendingPathComponent("SAM3")
            let accelerator = SAM3CoreML(models: Self.models)
            // What the app bundles: the Core ML models, and the rest of SAM 3.1's files beside them.
            // Asked for by OSCURU_SAM3_COREML, so missing files fail rather than skip.
            guard accelerator.runs(.image), accelerator.runs(.detect), SAM3Finder.hasModels(in: files, besides: accelerator) else {
                return XCTFail("SAM 3.1 has not been fetched (scripts/fetch-models.sh)")
            }
            let finder = try SAM3Finder(models: files, library: ONNXFinderTests.library, accelerator: accelerator)
            let report = try FinderReference.score(finder)
            print(report.described)
            for kind in FinderReference.Kind.allCases {
                let scores = report.scores(kind)
                let exported = try XCTUnwrap(SAM3FinderTests.exported[kind])
                XCTAssertGreaterThanOrEqual(scores.iou, exported.iou - 0.02, "\(kind): \(scores.described)")
                XCTAssertLessThanOrEqual(scores.missed + scores.falseFinds, exported.mistakes + 1, "\(kind): \(scores.described)")
            }
            print(finder.speedTest(picture: FinderPicture(width: 1024, height: 768, rgb: [UInt8](repeating: 128, count: 1024 * 768 * 3))))
        }

        /// Where each step of the image pass and the detector would run here: every step is on some chip.
        func testWhereEachStepRuns() async throws {
            guard ProcessInfo.processInfo.environment["OSCURU_SAM3_COREML"] != nil else { throw XCTSkip("set OSCURU_SAM3_COREML to score SAM 3.1 on Core ML") }
            for file in [SAM3Finder.File.image, .detect] {
                let plan = try await SAM3CoreML.computePlan(compiled: try XCTUnwrap(SAM3CoreML.url(file, in: Self.models)), units: .all)
                print(file.rawValue, plan)
                XCTAssertTrue(plan.contains("steps"), plan)
            }
        }
    }
#endif
