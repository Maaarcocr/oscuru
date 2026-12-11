import Foundation

/// Where the sky is, from the depth model's estimate: the sky is the part of the picture the model
/// puts at no distance from infinity, joined to the top of the frame, its edge then snapped to the
/// picture's own edges (branches, roofs). Nothing else is run, so it costs no model of its own.
public enum SkyMatte {
    /// The sky's weight, 0 to 1, on the depth map's grid (rows from the top), or nil when the
    /// picture has no sky. `inverseDepth` is the model's raw output (larger is nearer); `luma` the
    /// picture's brightness, 0 to 1, on the same grid.
    public static func estimate(inverseDepth: [Float], luma: [Float], width: Int, height: Int) -> [Float]? {
        let count = width * height
        guard count > 0, inverseDepth.count == count, luma.count == count else { return nil }
        let finite = inverseDepth.filter(\.isFinite).sorted()
        guard let top = finite.isEmpty ? nil : finite[Int(Double(finite.count - 1) * 0.99)], top > 0 else { return nil }
        // How near, as a fraction of the nearest part of the picture: the sky sits at about 0.
        let nearness = inverseDepth.map { $0.isFinite ? Double(max(0, $0)) / Double(top) : 0 }
        let soft = nearness.map { 1 - ColorPipeline.smoothstep(farthest, farthest * 4, $0) }
        // Only what reaches the top of the frame through far-away picture is sky: a far wall seen
        // through a window, or the far side of a valley, is not.
        var reached = [Bool](repeating: false, count: count)
        var queue: [Int] = (0..<width).filter { soft[$0] > 0.5 }
        for index in queue { reached[index] = true }
        while let index = queue.popLast() {
            let x = index % width
            let y = index / width
            for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                let nx = x + dx
                let ny = y + dy
                guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                let next = ny * width + nx
                if !reached[next], soft[next] > 0.5 {
                    reached[next] = true
                    queue.append(next)
                }
            }
        }
        // The soft edge one step around what was reached stays, so the sky's edge is not cut hard.
        var matte = [Float](repeating: 0, count: count)
        for y in 0..<height {
            for x in 0..<width {
                var near = false
                for dy in -1...1 {
                    for dx in -1...1 {
                        let nx = x + dx
                        let ny = y + dy
                        if nx >= 0, nx < width, ny >= 0, ny < height, reached[ny * width + nx] { near = true }
                    }
                }
                if near { matte[y * width + x] = Float(soft[y * width + x]) }
            }
        }
        guard Double(matte.reduce(0, +)) >= minimumShare * Double(count) else { return nil }
        return EdgeSnap.snap(mask: matte, guide: luma, width: width, height: height, strength: edgeStrength)
    }

    /// Nearness (of the nearest part) at which the sky starts to fade out, reaching none at four times it.
    public static let farthest = 0.015
    /// A sky smaller than this share of the picture is taken for noise: no sky.
    public static let minimumShare = 0.002
    /// How firmly the sky's edge follows the picture's edges (`EdgeSnap`).
    public static let edgeStrength = 0.6
}
