import Foundation
import OscuruCore

#if canImport(Android)
  import Android
#endif

/// The finder Oscuru carries itself (`Finder`), on ONNX Runtime, the same on every platform: the
/// models chosen by scoring them on the reference photos (ios/Tests/MaskReference) against the
/// phone's own (`VisionFinder`). scripts/fetch-models.sh fetches them, pinned; each is loaded when
/// first wanted. They only find what is there; they never make pixels.
///
/// - Subject: BiRefNet-V2 lite (MIT): what stands out, at 1024 × 1024.
/// - People: RF-DETR segmentation small (Apache-2.0): every person it is sure of.
/// - Tapped objects: SAM 2.1 small (Apache-2.0): the picture read once, then each tap.
/// - Sky: SkySeg (MIT), a U²-Net trained for the sky.
/// - Depth: Depth Anything V2 small (Apache-2.0).
public final class ONNXFinder: Finder, @unchecked Sendable {
    public let name = "ONNX"

    /// Where each model is, under the models folder (as fetch-models.sh lays them out).
    public enum File: String, CaseIterable, Sendable {
        case subject = "BiRefNet-V2_lite-DIS5K/onnx/model.onnx"
        case people = "rf-detr-seg-small-ONNX/onnx/model.onnx"
        case objectEncoder = "sam2.1-hiera-small-ONNX/onnx/vision_encoder.onnx"
        case objectDecoder = "sam2.1-hiera-small-ONNX/onnx/prompt_encoder_mask_decoder.onnx"
        case sky = "skyseg/skyseg.onnx"
        case depth = "depth-anything-v2-small/onnx/model.onnx"
    }

    private let folder: URL
    private let threads: Int
    private let lock = NSLock()
    private var loaded: [File: ONNXModel] = [:]
    /// The last picture an object was selected in, read by the encoder.
    private var reading: (picture: FinderPicture, embeddings: [ONNXModel.Output])?
    private var lastDepth: (picture: FinderPicture, map: DepthMap?)?

    /// The models under `folder`, with ONNX Runtime loaded from `library`; each run on up to
    /// `threads` threads (0: ONNX Runtime's choice).
    public init(models folder: URL, library: String, threads: Int = 0) throws {
        try ONNXModel.load(library: library)
        self.folder = folder
        self.threads = threads
    }

    /// Whether every model is in `folder`.
    public static func hasModels(in folder: URL) -> Bool {
        File.allCases.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.rawValue).path) }
    }

    /// Unloads every model (hundreds of megabytes each) and forgets the kept readings.
    public func letGo() {
        lock.withLock {
            loaded = [:]
            reading = nil
            lastDepth = nil
        }
    }

    private func model(_ file: File) -> ONNXModel? {
        lock.withLock {
            if let model = loaded[file] { return model }
            let model = try? ONNXModel(folder.appendingPathComponent(file.rawValue), threads: threads)
            loaded[file] = model
            return model
        }
    }

    public func subject(in picture: FinderPicture) -> ReferenceMatte? {
        guard let model = model(.subject) else { return nil }
        let input = Tensors.planes(picture, width: 1024, height: 1024, mean: Tensors.imageNet.mean, spread: Tensors.imageNet.spread)
        guard let output = try? model.run([.init("input_image", shape: [1, 3, 1024, 1024], input)], outputs: ["output_image"]).first else { return nil }
        let matte = ReferenceMatte(width: 1024, height: 1024, values: output.values.map(Tensors.sigmoid))
        return matte.values.contains { $0 >= ReferenceRenderer.foundMatte } ? matte : nil
    }

    /// RF-DETR's queries are each a thing with a class and a mask: the masks of every person it
    /// is at least even odds sure of, joined.
    public func people(in picture: FinderPicture) -> ReferenceMatte? {
        guard let model = model(.people) else { return nil }
        let input = Tensors.planes(picture, width: 384, height: 384, mean: Tensors.imageNet.mean, spread: Tensors.imageNet.spread)
        guard let outputs = try? model.run([.init("pixel_values", shape: [1, 3, 384, 384], input)], outputs: ["logits", "pred_masks"]),
            outputs[0].shape.count == 3, outputs[1].shape.count == 4
        else { return nil }
        let (queries, classes) = (outputs[0].shape[1], outputs[0].shape[2])
        let (height, width) = (outputs[1].shape[2], outputs[1].shape[3])
        let plane = width * height
        var matte = [Float](repeating: 0, count: plane)
        var found = false
        for query in 0..<queries where Tensors.sigmoid(outputs[0].values[query * classes + Self.person]) >= 0.5 {
            found = true
            for index in 0..<plane { matte[index] = max(matte[index], Tensors.sigmoid(outputs[1].values[query * plane + index])) }
        }
        return found && matte.contains(where: { $0 >= 0.5 }) ? ReferenceMatte(width: width, height: height, values: matte) : nil
    }

    /// COCO's class for a person, as RF-DETR numbers them.
    static let person = 1

    /// SkySeg at 320 × 320; nil where it finds no more than `SkyMatte.minimumShare` of the picture.
    public func sky(in picture: FinderPicture) -> ReferenceMatte? {
        guard let model = model(.sky) else { return nil }
        let input = Tensors.planes(picture, width: 320, height: 320, mean: Tensors.imageNet.mean, spread: Tensors.imageNet.spread)
        guard let output = try? model.run([.init("input.1", shape: [1, 3, 320, 320], input)], outputs: [Self.skyOutput]).first,
            output.shape.count == 4
        else { return nil }
        let matte = ReferenceMatte(width: output.shape[3], height: output.shape[2], values: output.values.map { min(1, max(0, $0)) })
        let share = Double(matte.values.filter { $0 >= 0.5 }.count) / Double(matte.values.count)
        return share > SkyMatte.minimumShare ? matte : nil
    }

    /// SkySeg's fused output (U²-Net's first; the others are its side outputs).
    static let skyOutput = "1959"

    public func object(in picture: FinderPicture, points: [[Double]], exclude: [[Double]]) -> ReferenceMatte? {
        guard !points.isEmpty, let encoder = model(.objectEncoder), let decoder = model(.objectDecoder) else { return nil }
        let embeddings: [ONNXModel.Output]
        if let kept = lock.withLock({ reading }), kept.picture == picture {
            embeddings = kept.embeddings
        } else {
            let input = Tensors.planes(picture, width: 1024, height: 1024, mean: Tensors.imageNet.mean, spread: Tensors.imageNet.spread)
            guard
                let read = try? encoder.run(
                    [.init("pixel_values", shape: [1, 3, 1024, 1024], input)], outputs: ["image_embeddings.0", "image_embeddings.1", "image_embeddings.2"])
            else { return nil }
            embeddings = read
            lock.withLock { reading = (picture, read) }
        }
        // Points on the 1024 × 1024 picture the encoder read: 1 a part of the thing, 0 not.
        let all = points + exclude
        let coordinates = all.flatMap { [Float($0[0] * 1024), Float($0[1] * 1024)] }
        let labels = points.map { _ in Int64(1) } + exclude.map { _ in Int64(0) }
        var inputs: [ONNXModel.Input] = [
            .init("input_points", shape: [1, 1, all.count, 2], coordinates),
            .init("input_labels", shape: [1, 1, all.count], integers: labels),
            .init("input_boxes", shape: [1, 0, 4], []),
        ]
        for (index, embedding) in embeddings.enumerated() {
            inputs.append(.init("image_embeddings.\(index)", shape: embedding.shape, embedding.values))
        }
        guard let decoded = try? decoder.run(inputs, outputs: ["pred_masks", "object_score_logits"]), decoded.count == 2 else { return nil }
        // No thing there at all.
        if let score = decoded[1].values.first, score < 0 { return nil }
        // Three masks, from a part to the whole: a tap asks for the whole thing, the largest.
        let masks = decoded[0]
        guard masks.shape.count == 5 else { return nil }
        let (count, height, width) = (masks.shape[2], masks.shape[3], masks.shape[4])
        let plane = width * height
        let largest = (0..<count).max { a, b in
            masks.values[(a * plane)..<((a + 1) * plane)].filter { $0 > 0 }.count < masks.values[(b * plane)..<((b + 1) * plane)].filter { $0 > 0 }.count
        } ?? 0
        let values = masks.values[(largest * plane)..<((largest + 1) * plane)].map(Tensors.sigmoid)
        return values.contains { $0 >= 0.5 } ? ReferenceMatte(width: width, height: height, values: values) : nil
    }

    /// Depth Anything at 518 pixels on the long side (both sides a multiple of 14), as Apple's
    /// conversion of it runs on the phone.
    public func depth(in picture: FinderPicture) -> DepthMap? {
        if let kept = lock.withLock({ lastDepth }), kept.picture == picture { return kept.map }
        guard let model = model(.depth) else { return nil }
        let long = 518.0
        let scale = long / Double(max(picture.width, picture.height))
        let width = max(14, Int((Double(picture.width) * scale / 14).rounded()) * 14)
        let height = max(14, Int((Double(picture.height) * scale / 14).rounded()) * 14)
        let input = Tensors.planes(picture, width: width, height: height, mean: Tensors.imageNet.mean, spread: Tensors.imageNet.spread)
        let map = (try? model.run([.init("pixel_values", shape: [1, 3, height, width], input)], outputs: ["predicted_depth"]).first).flatMap { output in
            output.shape.count == 3 ? DepthMap(inverseDepth: output.values, width: output.shape[2], height: output.shape[1]) : nil
        }
        lock.withLock { lastDepth = (picture, map) }
        return map
    }
}
