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

        /// Loads the model now and says how many seconds that took. The first load on a chip compiles
        /// the model for it, and Core ML keeps that copy for later loads until the app or iOS is
        /// updated: on an iPhone 18 Pro (iOS 27) the Neural Engine's first load takes over a minute, the
        /// ones after it under a second. So the app does this ahead of time, in the background.
        @discardableResult
        public func prepare() throws -> Double {
            let start = Date()
            _ = try loaded()
            return Date().timeIntervalSince(start)
        }

        /// Where Core ML would run each step of the model at `url` on `units`, by Core ML's own
        /// plan for this machine: for each chip, how many steps and what share of Core ML's estimate
        /// of the work, and which kinds of step run anywhere but the Neural Engine. Steps that only
        /// hold weights are left out.
        public static func computePlan(compiled url: URL, units: MLComputeUnits) async throws -> String {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            let plan = try await MLComputePlan.load(contentsOf: url, configuration: configuration)
            guard case .program(let program) = plan.modelStructure, let main = program.functions["main"] else {
                throw ONNXModel.Failure(description: "the Core ML image pass is not an ML program with a main function")
            }
            struct Chip {
                var steps = 0
                var cost = 0.0
                var kinds: [String: Int] = [:]
            }
            var chips: [String: Chip] = [:]
            func walk(_ block: MLModelStructure.Program.Block) {
                for operation in block.operations {
                    for inner in operation.blocks { walk(inner) }
                    guard let usage = plan.deviceUsage(for: operation) else { continue }
                    let chip: String
                    switch usage.preferred {
                    case .neuralEngine: chip = "Neural Engine"
                    case .gpu: chip = "Graphics"
                    case .cpu: chip = "Processor"
                    @unknown default: chip = "Other"
                    }
                    chips[chip, default: Chip()].steps += 1
                    chips[chip, default: Chip()].cost += plan.estimatedCost(of: operation)?.weight ?? 0
                    chips[chip, default: Chip()].kinds[operation.operatorName, default: 0] += 1
                }
            }
            walk(main.block)
            let total = max(chips.values.reduce(0) { $0 + $1.cost }, .leastNonzeroMagnitude)
            return chips.sorted { $0.value.cost > $1.value.cost }.map { name, chip in
                var line = String(format: "%@: %d steps, %.0f%% of the work", name, chip.steps, 100 * chip.cost / total)
                if name != "Neural Engine" {
                    let kinds = chip.kinds.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                    line += " (" + kinds.map { "\($0.key) \($0.value)" }.joined(separator: ", ") + ")"
                }
                return line
            }.joined(separator: "\n")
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
