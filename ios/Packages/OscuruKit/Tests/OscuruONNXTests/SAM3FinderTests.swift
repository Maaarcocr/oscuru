import FinderReference
import Foundation
import OscuruCore
import XCTest

@testable import OscuruONNX

/// SAM 3.1 alone (`SAM3Finder`, the files the app bundles) on the reference photos, held to the
/// scores its 4-bit phone files had when exported, and timed the way the app's speed test times it.
final class SAM3FinderTests: XCTestCase {
    /// ios/ModelSources/onnx/sam3, where scripts/fetch-models.sh puts the files.
    static let models = ONNXFinderTests.models.appendingPathComponent("sam3")

    private func finder() throws -> SAM3Finder {
        guard FileManager.default.fileExists(atPath: ONNXFinderTests.library) else { throw XCTSkip("ONNX Runtime has not been fetched (scripts/fetch-webgpu.sh)") }
        guard SAM3Finder.hasModels(in: Self.models) else { throw XCTSkip("SAM 3.1 has not been fetched (scripts/fetch-models.sh)") }
        return try SAM3Finder(models: Self.models, library: ONNXFinderTests.library)
    }

    func testSAM3OnTheReferencePhotos() throws {
        let report = try FinderReference.score(try finder())
        print(report.described)
        for kind in FinderReference.Kind.allCases {
            let scores = report.scores(kind)
            let chosen = try XCTUnwrap(Self.exported[kind])
            XCTAssertGreaterThanOrEqual(scores.iou, chosen.iou - 0.02, "\(kind): \(scores.described)")
            XCTAssertLessThanOrEqual(scores.missed + scores.falseFinds, chosen.mistakes, "\(kind): \(scores.described)")
            if let vision = FinderReference.vision[kind] {
                print(String(format: "SAM 3.1 %@ against Vision: IoU %+.3f, edges %+.3f", kind.rawValue, scores.iou - vision.iou, scores.edges - vision.edges))
            }
        }
    }

    /// What the 4-bit files scored in the Python harness (ONNX Runtime 1.29 on the processor).
    static let exported: [FinderReference.Kind: (iou: Double, mistakes: Int)] = [
        .subject: (0.901, 0), .people: (0.844, 1), .sky: (0.893, 3), .object: (0.837, 0),
    ]

    func testTheSpeedTestReportsEveryStep() throws {
        let finder = try finder()
        let picture = FinderPicture(width: 64, height: 48, rgb: (0..<(64 * 48 * 3)).map { UInt8($0 % 251) })
        var steps: [String] = []
        let report = finder.speedTest(picture: picture, rounds: 1) { steps.append($0) }
        print(report)
        for line in ["SAM 3.1", "First mask from cold", "People on a new photo", "Sky on a new photo", "Subject on a new photo", "All three", "First tap"] {
            XCTAssertTrue(report.contains(line), line)
        }
        XCTAssertEqual(steps.first, "opening the models")
    }
}
