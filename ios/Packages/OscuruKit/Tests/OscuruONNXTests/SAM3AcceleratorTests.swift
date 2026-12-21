import Foundation
import OscuruCore
import XCTest

@testable import OscuruONNX

/// SAM3Finder with every model run by an accelerator and no ONNX Runtime at all, as on Android
/// (LiteRT): it never loads ONNX Runtime, and passes what the image model gave back untouched.
final class SAM3AcceleratorTests: XCTestCase {
    /// Runs every model: the image model's outputs are stand-ins (the reading's number), which must
    /// come back as the detector's and the tracker's inputs.
    private final class Everything: SAM3Accelerator, @unchecked Sendable {
        var runs: [String] = []

        func runs(_ file: SAM3Finder.File) -> Bool { file != .prompts }

        func run(_ file: SAM3Finder.File, _ inputs: [ONNXModel.Input], outputs: [String]) throws -> [ONNXModel.Output] {
            runs.append(file.rawValue)
            let named = Dictionary(uniqueKeysWithValues: inputs.map { ($0.name, $0) })
            switch file {
            case .image:
                XCTAssertEqual(named["pixels"]?.shape, [1, 3, 672, 672])
                return outputs.map { _ in ONNXModel.Output(shape: [1], values: [7]) }
            case .detect:
                XCTAssertEqual(named["d0"]?.floats, [7])
                XCTAssertEqual(named["valid"]?.integers?.count, 32)
                var scores = [Float](repeating: 0, count: 200)
                scores[3] = 0.9
                var masks = [Float](repeating: -5, count: 200 * 16)
                masks[3 * 16 + 5] = 5
                return [.init(shape: [1, 200], values: scores), .init(shape: [1, 200, 4, 4], values: masks), .init(shape: [1, 1, 4, 4], values: [Float](repeating: -5, count: 16))]
            case .tap:
                XCTAssertEqual(named["t0"]?.floats, [7])
                XCTAssertEqual(named["labels"]?.integers, [1, 0])
                return [.init(shape: [1, 1, 3, 2, 2], values: [5, -5, -5, -5, 5, 5, -5, -5, 5, 5, 5, -5]), .init(shape: [1, 1, 1], values: [1])]
            case .prompts:
                throw ONNXModel.Failure(description: "not a model")
            }
        }

        func letGo() {}
    }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sam3-accelerated-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 3 * (32 * 256 + 32) * 4).write(to: folder.appendingPathComponent("prompts.bin"))
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testEveryModelRunsWithoutONNXRuntime() throws {
        let folder = try folder()
        let accelerator = Everything()
        XCTAssertTrue(SAM3Finder.hasModels(in: folder, besides: accelerator))
        let finder = try SAM3Finder(models: folder, library: nil, accelerator: accelerator)
        let picture = FinderPicture(width: 8, height: 6, rgb: [UInt8](repeating: 128, count: 8 * 6 * 3))

        let people = try XCTUnwrap(finder.people(in: picture))
        XCTAssertEqual([people.width, people.height], [4, 4])
        XCTAssertEqual(people.values.filter { $0 >= 0.5 }.count, 1)
        XCTAssertNil(finder.subject(in: picture), "a map with nothing in it")

        // The largest of the three masks.
        let object = try XCTUnwrap(finder.object(in: picture, points: [[0.5, 0.5]], exclude: [[0.1, 0.1]]))
        XCTAssertEqual(object.values.filter { $0 >= 0.5 }.count, 3)
        XCTAssertEqual(accelerator.runs.filter { $0 == "image.onnx" }.count, 1, "the picture is read once")
    }

    func testWithoutONNXRuntimeSomethingMustRunEveryModel() throws {
        XCTAssertThrowsError(try SAM3Finder(models: try folder(), library: nil))
    }
}
