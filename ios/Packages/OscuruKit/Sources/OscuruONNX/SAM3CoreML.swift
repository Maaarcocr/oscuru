#if canImport(CoreML)
    import CoreML
    import Foundation

    /// SAM 3.1's image pass as a Core ML model (`SAM3ImagePass.mlmodelc`, 4-bit weights, computed in
    /// half precision), so the Neural Engine can read the picture; the detector and taps stay on ONNX
    /// Runtime. scripts/fetch-models.sh fetches and compiles it on macOS. The same pixels in, the
    /// same six feature levels out as `image.onnx`.
    public final class SAM3CoreMLImagePass: SAM3ImagePass, @unchecked Sendable {
        private let url: URL
        private let units: MLComputeUnits
        private let lock = NSLock()
        private var model: MLModel?

        public static let outputs = ["d0", "d1", "d2", "t0", "t1", "t2"]

        /// The compiled model at `url`, on `units` (all: Core ML chooses, the Neural Engine first).
        public init(compiled url: URL, units: MLComputeUnits = .all) {
            self.url = url
            self.units = units
        }

        public var label: String {
            switch units {
            case .cpuOnly: "with Core ML on the processor"
            case .cpuAndGPU: "with Core ML on the graphics processor"
            case .cpuAndNeuralEngine: "with Core ML on the Neural Engine"
            default: "with Core ML"
            }
        }

        public func open() throws { _ = try loaded() }

        private func loaded() throws -> MLModel {
            try lock.withLock {
                if let model { return model }
                let configuration = MLModelConfiguration()
                configuration.computeUnits = units
                let model = try MLModel(contentsOf: url, configuration: configuration)
                self.model = model
                return model
            }
        }

        public func run(pixels: [Float], side: Int) throws -> [ONNXModel.Output] {
            let model = try loaded()
            let input = try MLMultiArray(shape: [1, 3, side, side].map { NSNumber(value: $0) }, dataType: .float32)
            input.withUnsafeMutableBytes { raw, strides in
                // A fresh array is contiguous: strides are those of the shape.
                precondition(strides.last == 1)
                pixels.withUnsafeBytes { raw.copyMemory(from: $0) }
            }
            let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["pixels": input]))
            return try Self.outputs.map { name in
                guard let array = result.featureValue(for: name)?.multiArrayValue else {
                    throw ONNXModel.Failure(description: "the Core ML image pass gave no \(name)")
                }
                // MLShapedArray reads any layout and precision the model handed back.
                let shaped = MLShapedArray<Float>(converting: array)
                return ONNXModel.Output(shape: shaped.shape, values: shaped.scalars)
            }
        }

        public func letGo() {
            lock.withLock { model = nil }
        }
    }
#endif
