import FinderReference
import Foundation
import OscuruCore
import XCTest

@testable import OscuruEngine

/// The phone's own finder on the reference photos (`FinderReference`): the scores any finder that
/// replaces it is held to. With OSCURU_MASK_REPORT set, every photo's score is printed.
final class VisionFinderTests: XCTestCase {
  private func models() -> URL? {
    let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    for folder in ["Models", "ModelSources"] {
      let url = ios.appendingPathComponent(folder)
      if FileManager.default.fileExists(atPath: url.appendingPathComponent("\(DepthEstimator.name).mlmodelc").path)
        || FileManager.default.fileExists(atPath: url.appendingPathComponent("\(DepthEstimator.name).mlpackage").path)
      {
        return url
      }
    }
    return nil
  }

  func testVisionOnTheReferencePhotos() async throws {
    guard let models = models() else { throw XCTSkip("the depth model has not been fetched (scripts/fetch-models.sh)") }
    guard await ObjectSelection.prepare() else { throw XCTSkip("Vision's segmentation model is not on this Mac") }
    let report = try FinderReference.score(VisionFinder(models: models))
    print(report.described)
    // At least as well as Vision did when these were set (on CI's Macs), less a margin for its
    // versions to differ.
    for (kind, iou) in VisionFinderTests.floor {
      XCTAssertGreaterThanOrEqual(report.scores(kind).iou, iou, "\(kind): \(report.scores(kind).described)")
    }
  }

  static let floor: [FinderReference.Kind: Double] = [.subject: 0.5, .people: 0.5, .sky: 0.5, .object: 0.5]
}
