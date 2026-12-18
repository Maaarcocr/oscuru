#if canImport(CoreML)
    import CoreML
    import Foundation

    /// SAM 3.1's image pass and detector as Core ML models (`SAM3ImagePass.mlmodelc` and
    /// `SAM3DetectPass.mlmodelc`, 4-bit weights, computed in half precision), so the iPhone's
    /// graphics chip can run them; taps stay on ONNX Runtime. scripts/fetch-models.sh fetches and
    /// compiles them on macOS. The same inputs in and the same outputs out as `image.onnx` and
    /// `detect.onnx`.
    public final class SAM3CoreML: SAM3Accelerator, @unchecked Sendable {
        private let folder: URL
        private let units: MLComputeUnits
        private let lock = NSLock()
        private var loaded: [SAM3Finder.File: MLModel] = [:]

        /// The compiled model for each file it can run in place of ONNX Runtime.
        public static let compiled: [SAM3Finder.File: String] = [.image: "SAM3ImagePass.mlmodelc", .detect: "SAM3DetectPass.mlmodelc"]

        /// The compiled models in `folder`, on `units` (all: Core ML chooses).
        public init(models folder: URL, units: MLComputeUnits = .all) {
            self.folder = folder
            self.units = units
        }

        /// Where the compiled model for `file` is in `folder`, if it is there.
        public static func url(_ file: SAM3Finder.File, in folder: URL) -> URL? {
            guard let name = compiled[file] else { return nil }
            let url = folder.appendingPathComponent(name, isDirectory: true)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }

        public func runs(_ file: SAM3Finder.File) -> Bool { Self.url(file, in: folder) != nil }

        private func model(_ file: SAM3Finder.File) throws -> MLModel {
            try lock.withLock {
                if let model = loaded[file] { return model }
                guard let url = Self.url(file, in: folder) else { throw ONNXModel.Failure(description: "no Core ML model for \(file.rawValue)") }
                let configuration = MLModelConfiguration()
                configuration.computeUnits = units
                let model = try MLModel(contentsOf: url, configuration: configuration)
                loaded[file] = model
                return model
            }
        }

        public func run(_ file: SAM3Finder.File, _ inputs: [ONNXModel.Input], outputs: [String]) throws -> [ONNXModel.Output] {
            let model = try model(file)
            var features: [String: MLMultiArray] = [:]
            for input in inputs {
                let shape = input.shape.map { NSNumber(value: $0) }
                let array: MLMultiArray
                if let floats = input.floats {
                    array = try MLMultiArray(shape: shape, dataType: .float32)
                    // A fresh array is contiguous: strides are those of the shape.
                    array.withUnsafeMutableBytes { raw, _ in floats.withUnsafeBytes { raw.copyMemory(from: $0) } }
                } else {
                    // Core ML takes whole numbers as 32-bit.
                    let integers = (input.integers ?? []).map { Int32(clamping: $0) }
                    array = try MLMultiArray(shape: shape, dataType: .int32)
                    array.withUnsafeMutableBytes { raw, _ in integers.withUnsafeBytes { raw.copyMemory(from: $0) } }
                }
                features[input.name] = array
            }
            let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: features))
            return try outputs.map { name in
                guard let array = result.featureValue(for: name)?.multiArrayValue else {
                    throw ONNXModel.Failure(description: "the Core ML \(file.rawValue) gave no \(name)")
                }
                // MLShapedArray reads any layout and precision the model handed back.
                let shaped = MLShapedArray<Float>(converting: array)
                return ONNXModel.Output(shape: shaped.shape, values: shaped.scalars)
            }
        }

        public func letGo() {
            lock.withLock { loaded = [:] }
        }

        /// Where Core ML would run each step of the model at `url` on `units`, by Core ML's own
        /// plan for this machine: for each chip, how many steps and what share of Core ML's estimate
        /// of the work, and which kinds of step run anywhere but the chip doing most. Steps that
        /// only hold weights are left out.
        public static func computePlan(compiled url: URL, units: MLComputeUnits) async throws -> String {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            let plan = try await MLComputePlan.load(contentsOf: url, configuration: configuration)
            guard case .program(let program) = plan.modelStructure, let main = program.functions["main"] else {
                throw ONNXModel.Failure(description: "\(url.lastPathComponent) is not an ML program with a main function")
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
            let sorted = chips.sorted { $0.value.cost > $1.value.cost }
            return sorted.enumerated().map { index, entry in
                var line = String(format: "%@: %d steps, %.0f%% of the work", entry.key, entry.value.steps, 100 * entry.value.cost / total)
                if index > 0 {
                    let kinds = entry.value.kinds.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                    line += " (" + kinds.map { "\($0.key) \($0.value)" }.joined(separator: ", ") + ")"
                }
                return line
            }.joined(separator: "\n")
        }
    }
#endif
