import Foundation

/// A picture for the models that find things in a photo: 8-bit sRGB, three bytes a pixel, rows
/// from the top. The photo as developed, upright and uncropped (or framed, for a tapped object).
public struct FinderPicture: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let rgb: [UInt8]

    public init(width: Int, height: Int, rgb: [UInt8]) {
        precondition(width > 0 && height > 0 && rgb.count == width * height * 3, "a picture needs width × height RGB pixels")
        self.width = width
        self.height = height
        self.rgb = rgb
    }

    /// The picture's brightness (Rec. 709 weights on its encoded values), 0 to 1, averaged over
    /// the cells of a `width` × `height` grid laid over it.
    public func luma(width columns: Int, height rows: Int) -> [Float] {
        var sums = [Double](repeating: 0, count: columns * rows)
        var counts = [Double](repeating: 0, count: columns * rows)
        for y in 0..<height {
            let row = Swift.min(rows - 1, y * rows / height)
            for x in 0..<width {
                let column = Swift.min(columns - 1, x * columns / width)
                let base = (y * width + x) * 3
                let value = 0.2126 * Double(rgb[base]) + 0.7152 * Double(rgb[base + 1]) + 0.0722 * Double(rgb[base + 2])
                sums[row * columns + column] += value / 255
                counts[row * columns + column] += 1
            }
        }
        return zip(sums, counts).map { Float($1 > 0 ? $0 / $1 : 0) }
    }
}

/// What finds the subject, people, the sky, a tapped object and how far things are in a photo, for
/// its masks: the phone's own models (Vision and Core ML on Apple's devices, `VisionFinder`) or
/// models Oscuru carries (`ONNXFinder`). Every answer is a grey matte, 0 to 1, over the whole
/// picture asked about, rows from the top, at the model's own size; nil when there is none of it
/// or the model cannot run. They only find what is there; they never make pixels.
///
/// Each is scored on the same reference photos (ios/Tests/MaskReference, `MaskScore`), so one can
/// replace another only when the scores say it is as good.
public protocol Finder: AnyObject, Sendable {
    /// Its name in reports.
    var name: String { get }
    /// The picture's subjects: whatever stands out from the background, all of it.
    func subject(in picture: FinderPicture) -> ReferenceMatte?
    /// Every person.
    func people(in picture: FinderPicture) -> ReferenceMatte?
    /// The thing at `points` without what is at `exclude` ([x, y] fractions of the picture from its
    /// top-left corner).
    func object(in picture: FinderPicture, points: [[Double]], exclude: [[Double]]) -> ReferenceMatte?
    /// How far each part is, from the model's output (larger the nearer).
    func depth(in picture: FinderPicture) -> DepthMap?
    /// The sky.
    func sky(in picture: FinderPicture) -> ReferenceMatte?
    /// Lets go of loaded models and kept readings, all loaded again when next wanted: for when
    /// memory runs short.
    func letGo()
}

extension Finder {
    public func letGo() {}

    /// The sky from the depth estimate (`SkyMatte`): what is farthest and reaches the top of the
    /// frame, its edge snapped to the picture's.
    public func sky(in picture: FinderPicture) -> ReferenceMatte? {
        guard let map = depth(in: picture) else { return nil }
        return Self.sky(from: map, picture: picture)
    }

    /// `SkyMatte` over `map`, with the picture's brightness on the map's grid.
    public static func sky(from map: DepthMap, picture: FinderPicture) -> ReferenceMatte? {
        let luma = picture.luma(width: map.width, height: map.height)
        guard let sky = SkyMatte.estimate(inverseDepth: map.inverseDepth, luma: luma, width: map.width, height: map.height) else { return nil }
        return ReferenceMatte(width: map.width, height: map.height, values: sky)
    }
}
