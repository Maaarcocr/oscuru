import Foundation
import OscuruCore

#if canImport(Android)
  import Android
#endif

/// Meta's SAM 3.1 (SAM License; SAM 3's design with retrained weights) as one finder for every mask: the picture is read once, at 672 × 672,
/// and each mask is a small step after that.
///
/// - People and the sky: SAM 3's detector asked for "person" and "sky" (the words' features worked
///   out ahead of time with SAM 3.1's text encoder, so no text model is carried): every one it is at least even odds sure of.
/// - Subject: the same detector asked with a prompt learned for "the main subject" (four vectors
///   fitted with SAM 3 frozen, on COCO training photos; it carries over to 3.1 outside the reference set), read from its
///   map of the whole picture.
/// - Tapped objects: SAM 3.1's interactive tracker, with points to include and to leave out; the largest of its
///   three masks.
///
/// scripts/fetch-models.sh fetches the files: `image.onnx` (the image encoder in 4-bit weights,
/// with the detector's and the tracker's feature pyramids), `detect.onnx`, `tap.onnx` and
/// `prompts.bin`. It finds no depth.
public final class SAM3Finder: Finder, @unchecked Sendable {
    public let name = "SAM 3.1"

    /// The side of the square SAM 3.1 reads the picture at.
    public static let side = 672

    public enum File: String, CaseIterable, Sendable {
        case image = "image.onnx"
        case detect = "detect.onnx"
        case tap = "tap.onnx"
        case prompts = "prompts.bin"
    }

    /// The prompts in prompts.bin, in order.
    enum Prompt: Int, CaseIterable {
        case person, sky, subject
    }

    private let folder: URL
    private let threads: Int
    /// Reads the picture in place of `image.onnx` (the Neural Engine's own model, on Apple devices).
    private let imagePass: SAM3ImagePass?
    private let lock = NSLock()
    private var loaded: [File: ONNXModel] = [:]
    private var prompts: [(features: [Float], valid: [Int64])]?
    /// The last picture read, and what the encoder made of it.
    private var reading: (picture: FinderPicture, features: [ONNXModel.Output])?

    /// The files in `folder`, with ONNX Runtime loaded from `library` (ignored on iPhone, where it
    /// is linked in); each run on up to `threads` threads (0: ONNX Runtime's choice). With
    /// `imagePass`, the picture is read by it instead of `image.onnx`.
    public init(models folder: URL, library: String, threads: Int = 0, imagePass: SAM3ImagePass? = nil) throws {
        try ONNXModel.load(library: library)
        self.folder = folder
        self.threads = threads
        self.imagePass = imagePass
    }

    public static func hasModels(in folder: URL) -> Bool {
        File.allCases.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.rawValue).path) }
    }

    public func letGo() {
        lock.withLock {
            loaded = [:]
            reading = nil
        }
        imagePass?.letGo()
    }

    private func model(_ file: File) throws -> ONNXModel {
        try lock.withLock {
            if let model = loaded[file] { return model }
            let model = try ONNXModel(folder.appendingPathComponent(file.rawValue), threads: threads)
            loaded[file] = model
            return model
        }
    }

    /// prompts.bin: for each prompt, 32 × 256 features then 32 flags (1 a token, 0 padding), as
    /// little-endian floats.
    private func prompt(_ prompt: Prompt) throws -> (features: [Float], valid: [Int64]) {
        try lock.withLock {
            if prompts == nil {
                let data = try Data(contentsOf: folder.appendingPathComponent(File.prompts.rawValue))
                let size = 32 * 256 + 32
                guard data.count == size * Prompt.allCases.count * 4 else { throw ONNXModel.Failure(description: "prompts.bin is \(data.count) bytes") }
                let floats: [Float] = data.withUnsafeBytes { raw in
                    (0..<(data.count / 4)).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
                }
                prompts = Prompt.allCases.map { prompt in
                    let start = prompt.rawValue * size
                    return (Array(floats[start..<(start + 32 * 256)]), floats[(start + 32 * 256)..<(start + size)].map { Int64($0) })
                }
            }
            return prompts![prompt.rawValue]
        }
    }

    /// What the encoder makes of `picture`: the detector's three levels, then the tracker's.
    func read(_ picture: FinderPicture) throws -> [ONNXModel.Output] {
        if let kept = lock.withLock({ reading }), kept.picture == picture { return kept.features }
        let side = Self.side
        let input = Tensors.planes(picture, width: side, height: side, mean: [0.5, 0.5, 0.5], spread: [0.5, 0.5, 0.5])
        let features = try imagePass?.run(pixels: input, side: side)
            ?? model(.image).run([.init("pixels", shape: [1, 3, side, side], input)], outputs: ["d0", "d1", "d2", "t0", "t1", "t2"])
        lock.withLock { reading = (picture, features) }
        return features
    }

    /// The detector on the picture's reading, asked with `prompt`: each query's score, its mask's
    /// logits, and the logits of the map of the whole picture.
    func detect(_ features: [ONNXModel.Output], _ prompt: Prompt) throws -> (scores: ONNXModel.Output, masks: ONNXModel.Output, map: ONNXModel.Output) {
        let (words, valid) = try self.prompt(prompt)
        var inputs = (0..<3).map { ONNXModel.Input("d\($0)", shape: features[$0].shape, features[$0].values) }
        inputs.append(.init("prompt", shape: [1, 32, 256], words))
        inputs.append(.init("valid", shape: [1, 32], integers: valid))
        let outputs = try model(.detect).run(inputs, outputs: ["scores", "masks", "semantic"])
        return (outputs[0], outputs[1], outputs[2])
    }

    /// Every query at least even odds sure, joined.
    private func found(_ prompt: Prompt, in picture: FinderPicture) -> ReferenceMatte? {
        guard let features = try? read(picture), let (scores, masks, _) = try? detect(features, prompt), masks.shape.count == 4 else { return nil }
        let (height, width) = (masks.shape[2], masks.shape[3])
        let plane = width * height
        var matte = [Float](repeating: 0, count: plane)
        var any = false
        for query in scores.values.indices where scores.values[query] > 0.5 {
            any = true
            for index in 0..<plane { matte[index] = max(matte[index], Tensors.sigmoid(masks.values[query * plane + index])) }
        }
        return any && matte.contains(where: { $0 >= 0.5 }) ? ReferenceMatte(width: width, height: height, values: matte) : nil
    }

    public func people(in picture: FinderPicture) -> ReferenceMatte? { found(.person, in: picture) }

    public func sky(in picture: FinderPicture) -> ReferenceMatte? { found(.sky, in: picture) }

    /// The learned subject prompt's map of the whole picture; nil when it covers no more than a
    /// five-hundredth of it.
    public func subject(in picture: FinderPicture) -> ReferenceMatte? {
        guard let features = try? read(picture), let (_, _, map) = try? detect(features, .subject), map.shape.count == 4 else { return nil }
        let values = map.values.map(Tensors.sigmoid)
        let share = Double(values.filter { $0 >= 0.5 }.count) / Double(values.count)
        return share > 0.002 ? ReferenceMatte(width: map.shape[3], height: map.shape[2], values: values) : nil
    }

    public func object(in picture: FinderPicture, points: [[Double]], exclude: [[Double]]) -> ReferenceMatte? {
        guard !points.isEmpty, let features = try? read(picture), let (masks, object) = try? tap(features, points: points, exclude: exclude) else { return nil }
        // No thing there at all.
        if let score = object.values.first, score < 0 { return nil }
        // Three masks, from a part to the whole: a tap asks for the whole thing, the largest.
        guard masks.shape.count == 5 else { return nil }
        let (count, height, width) = (masks.shape[2], masks.shape[3], masks.shape[4])
        let plane = width * height
        let sizes = (0..<count).map { index in masks.values[(index * plane)..<((index + 1) * plane)].filter { $0 > 0 }.count }
        let largest = sizes.indices.max { sizes[$0] < sizes[$1] } ?? 0
        let values = masks.values[(largest * plane)..<((largest + 1) * plane)].map(Tensors.sigmoid)
        return values.contains { $0 >= 0.5 } ? ReferenceMatte(width: width, height: height, values: values) : nil
    }

    /// The tracker on the picture's reading: its three masks' logits, and whether a thing is there.
    func tap(_ features: [ONNXModel.Output], points: [[Double]], exclude: [[Double]]) throws -> (masks: ONNXModel.Output, object: ONNXModel.Output) {
        let all = points + exclude
        let side = Double(Self.side)
        var inputs = (3..<6).map { ONNXModel.Input("t\($0 - 3)", shape: features[$0].shape, features[$0].values) }
        inputs.append(.init("points", shape: [1, 1, all.count, 2], all.flatMap { [Float($0[0] * side), Float($0[1] * side)] }))
        inputs.append(.init("labels", shape: [1, 1, all.count], integers: points.map { _ in Int64(1) } + exclude.map { _ in Int64(0) }))
        let outputs = try model(.tap).run(inputs, outputs: ["masks", "object"])
        return (outputs[0], outputs[1])
    }

    public func depth(in picture: FinderPicture) -> DepthMap? { nil }
}

/// What reads a picture for `SAM3Finder` in place of `image.onnx`: the six feature levels, d0–d2
/// for the detector and t0–t2 for the tracker, from pixels as `image.onnx` takes them.
public protocol SAM3ImagePass: AnyObject, Sendable {
    /// Where it runs, for the speed test ("with Core ML").
    var label: String { get }
    func open() throws
    func run(pixels: [Float], side: Int) throws -> [ONNXModel.Output]
    func letGo()
}

extension SAM3Finder {
    /// How long each step takes on this device, as a report: opening the models, reading a picture
    /// (the first time and again), each of the three word masks, and taps. `step` hears each step
    /// as it starts.
    public func speedTest(picture: FinderPicture, step: (String) -> Void = { _ in }) throws -> String {
        letGo()
        func time<T>(_ work: () throws -> T) rethrows -> (T, Double) {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try work()
            return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
        }
        func seconds(_ value: Double) -> String { String(format: "%.2f s", value) }
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        var lines: [String] = ["SAM 3.1, \(Self.side) × \(Self.side), picture read \(imagePass?.label ?? "on the processor"), masks on the processor"]
        let sizes = File.allCases.map { file -> Int in
            ((try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(file.rawValue).path)[.size] as? Int) ?? 0)
                + ((try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(file.rawValue + "_data").path)[.size] as? Int) ?? 0)
        }
        lines.append("Files: \(sizes.reduce(0, +) / 1_000_000) MB")

        step("opening the models")
        let (_, open) = try time {
            if let imagePass { try imagePass.open() } else { _ = try model(.image) }
            _ = try model(.detect)
            _ = try model(.tap)
        }
        lines.append("Open the models: \(seconds(open))")

        var reads: [Double] = []
        var features: [ONNXModel.Output] = []
        for round in 1...3 {
            step("reading the picture (\(round) of 3)")
            lock.withLock { reading = nil }
            let (output, duration) = try time { try self.read(picture) }
            features = output
            reads.append(duration)
        }
        let reread = median(Array(reads.dropFirst()))
        lines.append("Read the picture: first \(seconds(reads[0])), then \(seconds(reread))")

        for prompt in Prompt.allCases {
            step("finding \(prompt)")
            var runs: [Double] = []
            for _ in 0..<3 { runs.append(try time { try detect(features, prompt) }.1) }
            lines.append("Find \(prompt == .person ? "people" : prompt == .sky ? "the sky" : "the subject"): \(seconds(median(runs)))")
        }

        step("tapping")
        let taps: [([[Double]], [[Double]])] = [
            ([[0.5, 0.5]], []), ([[0.3, 0.6]], []), ([[0.7, 0.4]], [[0.6, 0.4]]), ([[0.5, 0.8]], [[0.5, 0.6]]), ([[0.2, 0.2], [0.25, 0.3]], []),
        ]
        var tapped: [Double] = []
        for (points, exclude) in taps { tapped.append(try time { try tap(features, points: points, exclude: exclude) }.1) }
        lines.append("A tap: \(seconds(median(tapped)))")

        lines.append("First mask on a new photo: about \(seconds(reread + median(tapped))) once open, \(seconds(open + reads[0] + median(tapped))) from cold")
        letGo()
        return lines.joined(separator: "\n")
    }
}
