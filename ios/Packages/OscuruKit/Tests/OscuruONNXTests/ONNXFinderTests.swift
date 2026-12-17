import FinderReference
import Foundation
import OscuruCore
import XCTest

@testable import OscuruONNX

/// The models Oscuru carries (`ONNXFinder`) on the reference photos (`FinderReference`), held to
/// the scores they had when chosen and compared with the phone's own (`FinderReference.vision`).
/// With OSCURU_MASK_REPORT set, every photo's score is printed.
final class ONNXFinderTests: XCTestCase {
    /// ios/ModelSources/onnx, where scripts/fetch-models.sh puts the models.
    static let models = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ModelSources/onnx")

    /// ONNX Runtime as scripts/fetch-webgpu.sh fetches it, or OSCURU_ONNXRUNTIME.
    static let library = ProcessInfo.processInfo.environment["OSCURU_ONNXRUNTIME"]
        ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Vendor/onnxruntime/libonnxruntime.\(ONNXFinderTests.libraryExtension)").path

    #if os(macOS)
        static let libraryExtension = "dylib"
    #else
        static let libraryExtension = "so"
    #endif

    private func finder() throws -> ONNXFinder {
        guard FileManager.default.fileExists(atPath: Self.library) else { throw XCTSkip("ONNX Runtime has not been fetched (scripts/fetch-webgpu.sh)") }
        guard ONNXFinder.hasModels(in: Self.models) else { throw XCTSkip("the ONNX models have not been fetched (scripts/fetch-models.sh)") }
        return try ONNXFinder(models: Self.models, library: Self.library)
    }

    func testTheModelsOnTheReferencePhotos() throws {
        let report = try FinderReference.score(try finder())
        print(report.described)
        for kind in FinderReference.Kind.allCases {
            let scores = report.scores(kind)
            let chosen = try XCTUnwrap(Self.chosen[kind])
            XCTAssertGreaterThanOrEqual(scores.iou, chosen.iou - 0.02, "\(kind): \(scores.described)")
            XCTAssertGreaterThanOrEqual(scores.edges, chosen.edges - 0.02, "\(kind): \(scores.described)")
            XCTAssertLessThanOrEqual(scores.missed + scores.falseFinds, chosen.mistakes, "\(kind): \(scores.described)")
            if let vision = FinderReference.vision[kind] {
                print(String(format: "ONNX %@ against Vision: IoU %+.3f, edges %+.3f", kind.rawValue, scores.iou - vision.iou, scores.edges - vision.edges))
            }
        }
    }

    /// What the models scored when chosen (on Linux, ONNX Runtime 1.29 on the processor). Mistakes
    /// are photos missed plus photos where one was found with none there (the sky's eight are
    /// mostly water, snow or a white wall; see ios/Tests/MaskReference/README.md).
    static let chosen: [FinderReference.Kind: (iou: Double, edges: Double, mistakes: Int)] = [
        .subject: (0.883, 0.788, 0), .people: (0.830, 0.880, 0), .sky: (0.859, 0.826, 9), .object: (0.808, 0.823, 0),
    ]

    func testModelsLoadAgainAfterLettingGo() throws {
        let finder = try finder()
        let photo = try XCTUnwrap(FinderReference.load().first { $0.people.contains(true) })
        let before = try XCTUnwrap(finder.people(in: photo.picture))
        finder.letGo()
        XCTAssertEqual(finder.people(in: photo.picture)?.values, before.values)
    }

    func testAPictureIsResampledAsPillowResamplesIt() {
        // Two columns, black and white, halved: the mean; doubled: a ramp from the centres.
        let picture = FinderPicture(width: 2, height: 1, rgb: [0, 0, 0, 255, 255, 255])
        XCTAssertEqual(Tensors.planes(picture, width: 1, height: 1), [0.5, 0.5, 0.5], accuracy: 1e-6)
        let doubled = Tensors.planes(picture, width: 4, height: 1)
        XCTAssertEqual(Array(doubled[0..<4]), [0, 0.25, 0.75, 1], accuracy: 1e-6)
        // Planes, channels first, less the mean and over the spread.
        let red = FinderPicture(width: 1, height: 1, rgb: [255, 0, 0])
        XCTAssertEqual(Tensors.planes(red, width: 1, height: 1, mean: [0.5, 0.5, 0.5], spread: [0.5, 0.5, 0.5]), [1, -1, -1], accuracy: 1e-6)
    }
}

private func XCTAssertEqual(_ a: [Float], _ b: [Float], accuracy: Float, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.count, b.count, file: file, line: line)
    for (x, y) in zip(a, b) { XCTAssertEqual(x, y, accuracy: accuracy, file: file, line: line) }
}
