// promo-render PHOTO OUT SCRIPT...
//
// Develops PHOTO the way the app does and runs the assistant's SCRIPTs on it in order, as the steps
// of one instruction, in the app's own script runtime. Writes into OUT, at the photo's full size:
// original.png (as opened), step1.png, step2.png, … (after each script), the pictures the scripts
// asked for with photo.show (step1-show1.jpg, …), and steps.json (each step's settings and logs).
// PNGs are 16-bit sRGB, converted from the engine's Display P3.
import CoreGraphics
import Foundation
import ImageIO
import OscuruCore
import OscuruEngine
import OscuruScripting
import UniformTypeIdentifiers

/// What a script sees of the app: the app's PhotoRenderer, without the person's styles.
final class Host: ScriptHost {
    let engine: Engine
    let id: String
    let info: PhotoInfo

    init(engine: Engine, id: String, info: PhotoInfo) {
        self.engine = engine
        self.id = id
        self.info = info
    }

    func recipe(_ state: EditingState) -> RenderRecipe { RenderRecipe(state: state, defaults: info.defaults) }

    private func rect(_ region: ScriptRegion?) -> CGRect? {
        region.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
    }

    func analysis(of state: EditingState) -> ImageAnalysis? {
        guard let bitmap = try? engine.bitmap(id: id, recipe: recipe(state)) else { return nil }
        return ImageAnalysis(pixels: bitmap.pixels, width: bitmap.width, height: bitmap.height)
    }

    func image(of state: EditingState, region: ScriptRegion?, maxEdge: Int) -> Data? {
        try? engine.jpeg(id: id, recipe: recipe(state), options: RenderOptions(maxEdge: Double(maxEdge), region: rect(region)))
    }

    func maskImage(of state: EditingState, mask: Mask, region: ScriptRegion?, maxEdge: Int) -> (jpeg: Data, coverage: Double)? {
        try? engine.maskPreview(id: id, recipe: recipe(state), mask: mask, options: RenderOptions(maxEdge: Double(maxEdge), region: rect(region)))
    }

    func depthImage(of state: EditingState, region: ScriptRegion?, maxEdge: Int) -> Data? {
        try? engine.jpeg(id: id, recipe: recipe(state), options: RenderOptions(maxEdge: Double(maxEdge), region: rect(region), depth: true))
    }

    func frameReports(of state: EditingState) throws -> [Int: FrameReport]? {
        try engine.frameReports(id: id, recipe: recipe(state))
    }

    func styleNames() -> [String] { [] }
    func style(named name: String) -> Style? { nil }
    func saveStyle(name: String, state: EditingState) -> Bool { false }
    func deleteStyle(name: String) -> Bool { false }
}

enum Failure: Error { case usage, write(String), script(String) }

/// Writes a picture as a 16-bit sRGB PNG.
func writePNG(_ image: CGImage, to url: URL) throws {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let canvas = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 16, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw Failure.write(url.lastPathComponent) }
    canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard let srgb = canvas.makeImage(),
        let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw Failure.write(url.lastPathComponent) }
    CGImageDestinationAddImage(file, srgb, nil)
    guard CGImageDestinationFinalize(file) else { throw Failure.write(url.lastPathComponent) }
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    FileHandle.standardError.write("usage: promo-render PHOTO OUT SCRIPT...\n".data(using: .utf8)!)
    exit(2)
}
let photoURL = URL(fileURLWithPath: arguments[1])
let out = URL(fileURLWithPath: arguments[2], isDirectory: true)
let scripts = arguments.dropFirst(3).map { URL(fileURLWithPath: $0) }
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

let engine = Engine()
let id = "promo"
let info = try engine.open(id: id, url: photoURL)
let host = Host(engine: engine, id: id, info: info)
let runtime = ScriptRuntime(host: host)

func develop(_ state: EditingState, as name: String) throws {
    let image = try engine.image(id: id, recipe: host.recipe(state), options: RenderOptions())
    try writePNG(image, to: out.appendingPathComponent("\(name).png"))
    print("\(name).png: \(image.width) x \(image.height)")
}

let original = EditingState(defaults: info.defaults)
try develop(original, as: "original")
var state = original
var record: [[String: Any]] = []
for (index, script) in scripts.enumerated() {
    let step = "step\(index + 1)"
    let code = try String(contentsOf: script, encoding: .utf8)
    let outcome = await runtime.run(ScriptRequest(code: code, state: state, info: info, before: original), isCancelled: { false })
    for line in outcome.logs { print("\(step) log: \(line)") }
    if let error = outcome.error {
        print("\(step) (\(script.lastPathComponent)) failed: \(error.name): \(error.message) at line \(error.line ?? 0)")
        exit(1)
    }
    print("\(step) (\(script.lastPathComponent)) in \(outcome.durationMs) ms, returned \(outcome.returnValue ?? "nothing")")
    state = outcome.state
    try develop(state, as: step)
    for (n, shown) in outcome.shown.enumerated() {
        try shown.jpeg.write(to: out.appendingPathComponent("\(step)-show\(n + 1).jpg"))
    }
    let settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state))
    record.append(["script": script.lastPathComponent, "logs": outcome.logs, "returned": outcome.returnValue ?? NSNull(), "state": settings])
}
let json = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
try json.write(to: out.appendingPathComponent("steps.json"))
engine.close(id: id)
