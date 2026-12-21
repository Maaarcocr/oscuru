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
/// `prompts.bin`. It finds no depth itself: that comes from the finder given for it, if any.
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
    /// Runs some of the models in place of ONNX Runtime (Core ML's conversions, on Apple devices).
    private let accelerator: SAM3Accelerator?
    /// Where depth comes from (a depth model's finder).
    private let depthFinder: (any Finder)?
    private let lock = NSLock()
    private var loaded: [File: ONNXModel] = [:]
    private var prompts: [(features: [Float], valid: [Int64])]?
    /// The last picture read, and what the encoder made of it.
    private var reading: (picture: FinderPicture, features: [ONNXModel.Output])?

    /// The files in `folder`, with ONNX Runtime loaded from `library` (ignored on iPhone, where it
    /// is linked in); each run on up to `threads` threads (0: ONNX Runtime's choice). Files
    /// `accelerator` runs are run by it instead; without a `library`, it runs them all (Android:
    /// LiteRT) and ONNX Runtime is never loaded. Depth is `depth`'s.
    public init(models folder: URL, library: String?, threads: Int = 0, accelerator: SAM3Accelerator? = nil, depth: (any Finder)? = nil) throws {
        if let library {
            try ONNXModel.load(library: library)
        } else if let unrun = File.allCases.first(where: { $0 != .prompts && accelerator?.runs($0) != true }) {
            throw ONNXModel.Failure(description: "without ONNX Runtime, nothing runs \(unrun.rawValue)")
        }
        self.folder = folder
        self.threads = threads
        self.accelerator = accelerator
        depthFinder = depth
    }

    /// Whether `folder` has every file, but those `accelerator` runs.
    public static func hasModels(in folder: URL, besides accelerator: SAM3Accelerator? = nil) -> Bool {
        File.allCases.allSatisfy { file in
            accelerator?.runs(file) == true || FileManager.default.fileExists(atPath: folder.appendingPathComponent(file.rawValue).path)
        }
    }

    public func letGo() {
        lock.withLock {
            loaded = [:]
            reading = nil
        }
        accelerator?.letGo()
        depthFinder?.letGo()
    }

    private func model(_ file: File) throws -> ONNXModel {
        try lock.withLock {
            if let model = loaded[file] { return model }
            let model = try ONNXModel(folder.appendingPathComponent(file.rawValue), threads: threads)
            loaded[file] = model
            return model
        }
    }

    /// `file` on `inputs`, by the accelerator if it runs it, otherwise by ONNX Runtime.
    private func run(_ file: File, _ inputs: [ONNXModel.Input], outputs: [String]) throws -> [ONNXModel.Output] {
        if let accelerator, accelerator.runs(file) { return try accelerator.run(file, inputs, outputs: outputs) }
        return try model(file).run(inputs, outputs: outputs)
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
        let features = try run(.image, [.init("pixels", shape: [1, 3, side, side], input)], outputs: ["d0", "d1", "d2", "t0", "t1", "t2"])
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
        let outputs = try run(.detect, inputs, outputs: ["scores", "masks", "semantic"])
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
        let outputs = try run(.tap, inputs, outputs: ["masks", "object"])
        return (outputs[0], outputs[1])
    }

    public func depth(in picture: FinderPicture) -> DepthMap? { depthFinder?.depth(in: picture) }
}

/// What runs some of `SAM3Finder`'s models in place of ONNX Runtime: the same inputs in, by name,
/// and the same outputs out as the ONNX file. What it gives for the image model only ever comes
/// back to it, as the detector's and the tracker's inputs, so it may keep the features itself and
/// give stand-ins (LiteRT on Android keeps them where they were made).
public protocol SAM3Accelerator: AnyObject, Sendable {
    /// Whether it runs `file`.
    func runs(_ file: SAM3Finder.File) -> Bool
    func run(_ file: SAM3Finder.File, _ inputs: [ONNXModel.Input], outputs: [String]) throws -> [ONNXModel.Output]
    /// Lets go of the models it holds.
    func letGo()
}
