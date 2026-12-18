import Foundation

/// How well a found matte matches a true mask, both over the same picture: how much they overlap,
/// how close their edges lie, and whether something was found where something is. What a `Finder`
/// is judged by (ios/Tests/MaskReference).
public struct MaskScore: Codable, Equatable, Sendable {
    /// Intersection over union of the true mask and the matte held at 0.5. 1 when both are empty.
    public var iou: Double
    /// The boundary F-score: the share of each edge lying within `edgeTolerance` of the other's,
    /// the two shares' harmonic mean. 1 when both are empty, 0 when only one is.
    public var edges: Double
    /// The mean difference between the true mask (0 or 1) and the matte (0 to 1).
    public var meanError: Double
    /// Whether there is something to find: at least `foundShare` of the picture.
    public var truthFound: Bool
    /// Whether the matte found something: at least `foundShare` of the picture at 0.5 or more.
    public var found: Bool

    /// The least share of a picture that counts as something.
    public static let foundShare = 0.002
    /// How far apart edges may lie and still count as the same: a hundredth of the picture's diagonal.
    public static let edgeTolerance = 0.01

    /// `truth` (true inside) and `matte` over a `width` × `height` picture; a matte of another size is
    /// brought to it bilinearly. No matte is an empty one.
    public init(truth: [Bool], width: Int, height: Int, matte: ReferenceMatte?) {
        precondition(truth.count == width * height)
        let count = width * height
        let values: [Float] = {
            guard let matte else { return [Float](repeating: 0, count: count) }
            if matte.width == width, matte.height == height { return matte.values }
            return matte.resized(width: width, height: height)
        }()
        let held = values.map { $0 >= 0.5 }
        var intersection = 0
        var union = 0
        var error = 0.0
        for index in 0..<count {
            if truth[index] && held[index] { intersection += 1 }
            if truth[index] || held[index] { union += 1 }
            error += abs(Double(values[index]) - (truth[index] ? 1 : 0))
        }
        iou = union == 0 ? 1 : Double(intersection) / Double(union)
        meanError = error / Double(count)
        truthFound = Double(truth.filter { $0 }.count) >= Self.foundShare * Double(count)
        found = Double(held.filter { $0 }.count) >= Self.foundShare * Double(count)

        let trueEdge = Self.boundary(truth, width: width, height: height)
        let foundEdge = Self.boundary(held, width: width, height: height)
        let trueEdges = trueEdge.contains(true)
        let foundEdges = foundEdge.contains(true)
        if !trueEdges || !foundEdges {
            edges = trueEdges == foundEdges ? 1 : 0
        } else {
            let tolerance = Swift.max(1, Self.edgeTolerance * (Double(width * width + height * height)).squareRoot())
            let toTrue = Self.distances(to: trueEdge, width: width, height: height)
            let toFound = Self.distances(to: foundEdge, width: width, height: height)
            func share(_ edge: [Bool], _ distance: [Double]) -> Double {
                var near = 0
                var all = 0
                for index in 0..<count where edge[index] {
                    all += 1
                    if distance[index] <= tolerance { near += 1 }
                }
                return Double(near) / Double(all)
            }
            let precision = share(foundEdge, toTrue)
            let recall = share(trueEdge, toFound)
            edges = precision + recall == 0 ? 0 : 2 * precision * recall / (precision + recall)
        }
    }

    /// The pixels of a mask with a 4-neighbour outside it (beyond the picture counts as outside).
    static func boundary(_ mask: [Bool], width: Int, height: Int) -> [Bool] {
        var out = [Bool](repeating: false, count: mask.count)
        for y in 0..<height {
            for x in 0..<width where mask[y * width + x] {
                let inside = x > 0 && x < width - 1 && y > 0 && y < height - 1
                    && mask[y * width + x - 1] && mask[y * width + x + 1] && mask[(y - 1) * width + x] && mask[(y + 1) * width + x]
                out[y * width + x] = !inside
            }
        }
        return out
    }

    /// Each pixel's Euclidean distance to the nearest set pixel (Felzenszwalb and Huttenlocher's
    /// exact transform, rows then columns).
    static func distances(to set: [Bool], width: Int, height: Int) -> [Double] {
        let far = Double(width * width + height * height) + 1
        var squared = set.map { $0 ? 0 : far }
        func pass(_ f: [Double]) -> [Double] {
            let n = f.count
            var d = [Double](repeating: 0, count: n)
            var v = [Int](repeating: 0, count: n)
            var z = [Double](repeating: 0, count: n + 1)
            var k = 0
            z[0] = -.infinity
            z[1] = .infinity
            for q in 1..<n {
                var s = ((f[q] + Double(q * q)) - (f[v[k]] + Double(v[k] * v[k]))) / Double(2 * q - 2 * v[k])
                while s <= z[k] {
                    k -= 1
                    s = ((f[q] + Double(q * q)) - (f[v[k]] + Double(v[k] * v[k]))) / Double(2 * q - 2 * v[k])
                }
                k += 1
                v[k] = q
                z[k] = s
                z[k + 1] = .infinity
            }
            k = 0
            for q in 0..<n {
                while z[k + 1] < Double(q) { k += 1 }
                d[q] = Double((q - v[k]) * (q - v[k])) + f[v[k]]
            }
            return d
        }
        if width > 1 {
            for y in 0..<height {
                let row = pass(Array(squared[(y * width)..<((y + 1) * width)]))
                for x in 0..<width { squared[y * width + x] = row[x] }
            }
        }
        if height > 1 {
            for x in 0..<width {
                let column = pass((0..<height).map { squared[$0 * width + x] })
                for y in 0..<height { squared[y * width + x] = column[y] }
            }
        }
        return squared.map { $0.squareRoot() }
    }
}

/// Many `MaskScore`s of one kind of mask, summed up.
public struct MaskScores: Codable, Equatable, Sendable {
    public var cases: Int
    /// Means over the cases with something to find.
    public var iou: Double
    public var edges: Double
    /// Over every case.
    public var meanError: Double
    /// Cases with something to find where nothing was found.
    public var missed: Int
    /// Cases with nothing to find where something was.
    public var falseFinds: Int
    /// Cases with nothing to find.
    public var empty: Int

    public init(_ scores: [MaskScore]) {
        let full = scores.filter(\.truthFound)
        cases = scores.count
        iou = full.isEmpty ? 1 : full.map(\.iou).reduce(0, +) / Double(full.count)
        edges = full.isEmpty ? 1 : full.map(\.edges).reduce(0, +) / Double(full.count)
        meanError = scores.isEmpty ? 0 : scores.map(\.meanError).reduce(0, +) / Double(scores.count)
        missed = full.filter { !$0.found }.count
        empty = scores.count - full.count
        falseFinds = scores.filter { !$0.truthFound && $0.found }.count
    }

    public var described: String {
        String(format: "%d cases: IoU %.3f, edges %.3f, mean error %.4f, missed %d, found where nothing is %d of %d", cases, iou, edges, meanError, missed, falseFinds, empty)
    }
}
