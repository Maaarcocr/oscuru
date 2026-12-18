import FinderReference
import Foundation
import OscuruCore
import XCTest

@testable import OscuruEngine

/// The phone's own finder on the reference photos (`FinderReference`): the scores any finder that
/// replaces it is held to. It takes minutes on CI's Macs, so it runs only with
/// OSCURU_VISION_REFERENCE=1 (the Masks workflow). With OSCURU_MASK_REPORT set, every photo's score
/// is printed.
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
    guard ProcessInfo.processInfo.environment["OSCURU_VISION_REFERENCE"] == "1" else {
      throw XCTSkip("set OSCURU_VISION_REFERENCE=1 to score Vision on the reference photos")
    }
    guard let models = models() else { throw XCTSkip("the depth model has not been fetched (scripts/fetch-models.sh)") }
    guard await ObjectSelection.prepare() else { throw XCTSkip("Vision's segmentation model is not on this Mac") }
    let report = try FinderReference.score(VisionFinder(models: models))
    print(report.described)
    // At least as well as Vision did when measured (FinderReference.vision, on CI's Macs), less a
    // margin for its versions to differ. A drop here means the OS's models or our use of them changed.
    for kind in FinderReference.Kind.allCases {
      let measured = try XCTUnwrap(FinderReference.vision[kind])
      XCTAssertGreaterThanOrEqual(report.scores(kind).iou, measured.iou - 0.03, "\(kind): \(report.scores(kind).described)")
    }
  }
}
