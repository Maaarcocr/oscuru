import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Vision

/// The object at the points given, found by Vision's iterative segmentation on the device: a seed
/// point, then points that are part of it and points that are not. It only finds what is there; it
/// never makes pixels. Vision downloads its model the first time it is wanted (`prepare`).
@available(iOS 27, macOS 27, *)
public enum ObjectSelection {
  /// The most points, to include and to leave out, Vision takes for one object.
  public static let maxPoints = 13

  /// Vision's reading of one picture, kept so that more selections in it are quick.
  final class Reading: @unchecked Sendable {
    let handler: ImageRequestHandler

    init(_ picture: CGImage) {
      handler = ImageRequestHandler(picture)
    }
  }

  /// Fetches Vision's model if it is not on the device yet. True once it is there.
  @discardableResult
  public static func prepare() async -> Bool {
    let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
    if case .ready = await request.assetStatus { return true }
    do {
      try await request.downloadAssets()
      return true
    } catch {
      return false
    }
  }

  /// A grey mask of the object at `points` without what is at `exclude` (fractions of the picture
  /// from its top-left corner), over the whole picture. Nil when there is nothing there, or when the
  /// model cannot be had. Waits for the model the first time.
  static func select(in reading: Reading, points: [[Double]], exclude: [[Double]]) -> CGImage? {
    guard let first = points.first else { return nil }
    // Vision counts from the bottom-left corner.
    func normalized(_ point: [Double]) -> NormalizedPoint { NormalizedPoint(x: point[0], y: 1 - point[1]) }
    let request = GenerateIterativeSegmentationRequest(seedPoint: normalized(first))
    request.qualityLevel = .accurate
    do {
      for point in points.dropFirst() { try request.addIncludedPoint(normalized(point)) }
      for point in exclude { try request.addExcludedPoint(normalized(point)) }
    } catch {
      return nil
    }
    return waiting {
      guard await prepare() else { return nil }
      return try? await reading.handler.perform(request)?.cgImage
    }
  }

  /// Runs Vision's asynchronous work from the engine's own threads, which renders wait on (never from
  /// Swift's shared ones, which it would hold up).
  private static func waiting<T: Sendable>(_ work: @escaping @Sendable () async -> T?) -> T? {
    let result = Waited<T>()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      result.value = await work()
      done.signal()
    }
    done.wait()
    return result.value
  }
}

/// What a wait for asynchronous work came back with.
private final class Waited<T>: @unchecked Sendable {
  var value: T?
}

extension Effects {
  /// A selection's grey mask stretched over `frame`.
  static func objectMask(_ mask: CGImage, frame: CGRect) -> CIImage {
    let scaled = CIImage(cgImage: mask, options: [.colorSpace: NSNull()])
      .clampedToExtent()
      .samplingLinear()
      .transformed(by: CGAffineTransform(scaleX: frame.width / CGFloat(mask.width), y: frame.height / CGFloat(mask.height)))
      .transformed(by: CGAffineTransform(translationX: frame.minX, y: frame.minY))
    return opaque(scaled).cropped(to: frame)
  }
}
