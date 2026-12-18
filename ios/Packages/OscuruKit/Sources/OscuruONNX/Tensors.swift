import Foundation
import OscuruCore

#if canImport(Android)
  import Android
#endif

/// Pictures made into models' inputs and models' outputs made into mattes.
enum Tensors {
    /// The mean and spread ImageNet's models are trained to see colours with.
    static let imageNet: (mean: [Float], spread: [Float]) = ([0.485, 0.456, 0.406], [0.229, 0.224, 0.225])

    /// The picture resampled to `width` × `height` (stretched), as three planes of values from 0 to 1
    /// (channels first), each less `mean` and over `spread` when given. Resampled as Pillow's
    /// bilinear filter does (a triangle widened when shrinking), the way the models were evaluated.
    static func planes(_ picture: FinderPicture, width: Int, height: Int, mean: [Float]? = nil, spread: [Float]? = nil) -> [Float] {
        let across = weights(from: picture.width, to: width)
        let down = weights(from: picture.height, to: height)
        // Across first, into floats; then down.
        var rows = [Float](repeating: 0, count: picture.height * width * 3)
        for y in 0..<picture.height {
            for x in 0..<width {
                let (start, taps) = across[x]
                var sums: (Float, Float, Float) = (0, 0, 0)
                for (offset, weight) in taps.enumerated() {
                    let base = (y * picture.width + start + offset) * 3
                    sums.0 += weight * Float(picture.rgb[base])
                    sums.1 += weight * Float(picture.rgb[base + 1])
                    sums.2 += weight * Float(picture.rgb[base + 2])
                }
                let base = (y * width + x) * 3
                rows[base] = sums.0
                rows[base + 1] = sums.1
                rows[base + 2] = sums.2
            }
        }
        let plane = width * height
        var out = [Float](repeating: 0, count: plane * 3)
        for y in 0..<height {
            let (start, taps) = down[y]
            for x in 0..<width {
                for channel in 0..<3 {
                    var sum: Float = 0
                    for (offset, weight) in taps.enumerated() { sum += weight * rows[((start + offset) * width + x) * 3 + channel] }
                    var value = Swift.min(255, Swift.max(0, sum)) / 255
                    if let mean { value -= mean[channel] }
                    if let spread { value /= spread[channel] }
                    out[channel * plane + y * width + x] = value
                }
            }
        }
        return out
    }

    /// For each output position, the first source position it reads and the weights from there.
    private static func weights(from size: Int, to target: Int) -> [(Int, [Float])] {
        let scale = Double(size) / Double(target)
        let widen = Swift.max(1, scale)
        let support = widen
        return (0..<target).map { index in
            let centre = (Double(index) + 0.5) * scale
            let first = Swift.max(0, Int((centre - support + 0.5).rounded(.down)))
            let last = Swift.min(size, Int((centre + support + 0.5).rounded(.down)))
            var taps: [Float] = []
            for source in first..<Swift.max(first + 1, last) {
                let distance = abs((Double(source) - centre + 0.5) / widen)
                taps.append(Float(Swift.max(0, 1 - distance)))
            }
            let total = taps.reduce(0, +)
            return (first, total > 0 ? taps.map { $0 / total } : taps)
        }
    }

    static func sigmoid(_ value: Float) -> Float { 1 / (1 + exp(-value)) }
}
