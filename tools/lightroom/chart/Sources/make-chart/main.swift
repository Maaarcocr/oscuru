import Foundation
import OscuruCore

// make-chart <iphone.dng> <chart.dng> <chart.json>
//
// Writes a chart of flat patches in the camera's own linear RGB on a mid-grey surround:
// - a grey ramp of 48 steps from 2^-14 to 1 (the sensor's white), each a multiple of the
//   camera's neutral, so it is grey under the as-shot white balance;
// - 24 hues × 4 saturations × 4 levels of colour, also built on the neutral.
// chart.json lists every patch, its rectangle in pixels and its camera RGB, so renders of the
// chart from Lightroom and from Oscuru can be read patch by patch.

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write("usage: make-chart <iphone.dng> <chart.dng> <chart.json>\n".data(using: .utf8)!)
    exit(2)
}
let source = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))

/// The camera's neutral under the as-shot light (AsShotNeutral, tag 50728, in the first IFD), or
/// equal channels when the file has none.
func asShotNeutral(_ data: Data) -> [Double] {
    let bytes = [UInt8](data)
    guard bytes.count > 8 else { return [1, 1, 1] }
    let little = bytes[0] == 0x49
    func u16(_ at: Int) -> Int {
        let a = Int(bytes[at]), b = Int(bytes[at + 1])
        return little ? a | b << 8 : a << 8 | b
    }
    func u32(_ at: Int) -> Int {
        let a = Int(bytes[at]), b = Int(bytes[at + 1]), c = Int(bytes[at + 2]), d = Int(bytes[at + 3])
        return little ? a | b << 8 | c << 16 | d << 24 : a << 24 | b << 16 | c << 8 | d
    }
    let ifd = u32(4)
    guard ifd + 2 <= bytes.count else { return [1, 1, 1] }
    for index in 0..<u16(ifd) {
        let entry = ifd + 2 + index * 12
        guard entry + 12 <= bytes.count, u16(entry) == 50728, u32(entry + 4) == 3 else { continue }
        let offset = u32(entry + 8)
        guard offset + 24 <= bytes.count else { break }
        return (0..<3).map { Double(u32(offset + $0 * 8)) / Double(max(1, u32(offset + $0 * 8 + 4))) }
    }
    return [1, 1, 1]
}

let neutral: [Double] = {
    let n = asShotNeutral(source)
    let top = n.max() ?? 1
    return n.map { $0 / top }
}()

let patch = 64
let gap = 8
let pitch = patch + gap
let columns = 24
let margin = 64
let rampSteps = 48
let hues = 24
let saturations = [0.25, 0.5, 0.75, 1.0]
let levels = [0.03, 0.1, 0.3, 0.7]
let rows = rampSteps / columns + saturations.count * levels.count
let width = margin * 2 + columns * pitch - gap
let height = margin * 2 + rows * pitch - gap
let surround = 0.18

var pixels = [Double](repeating: 0, count: width * height * 3)
for i in 0..<(width * height) {
    for c in 0..<3 { pixels[i * 3 + c] = surround * neutral[c] }
}

struct Patch: Codable {
    var name: String
    var x: Int
    var y: Int
    var width: Int
    var height: Int
    /// Linear camera RGB, 0 to 1 of the sensor's white.
    var rgb: [Double]
}
var patches: [Patch] = []

@MainActor func place(_ name: String, row: Int, column: Int, rgb: [Double]) {
    let x = margin + column * pitch
    let y = margin + row * pitch
    for py in y..<(y + patch) {
        for px in x..<(x + patch) {
            for c in 0..<3 { pixels[(py * width + px) * 3 + c] = rgb[c] }
        }
    }
    patches.append(Patch(name: name, x: x, y: y, width: patch, height: patch, rgb: rgb))
}

for step in 0..<rampSteps {
    let stops = -14 + 14 * Double(step) / Double(rampSteps - 1)
    let value = pow(2, stops)
    place(String(format: "grey %+.2f EV", stops), row: step / columns, column: step % columns, rgb: neutral.map { $0 * value })
}

/// A fully saturated colour of this hue, red at 0°, as camera RGB before the neutral.
func hueColour(_ degrees: Double) -> [Double] {
    let h = (degrees / 60).truncatingRemainder(dividingBy: 6)
    let x = 1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)
    switch Int(h) {
    case 0: return [1, x, 0]
    case 1: return [x, 1, 0]
    case 2: return [0, 1, x]
    case 3: return [0, x, 1]
    case 4: return [x, 0, 1]
    default: return [1, 0, x]
    }
}

var row = rampSteps / columns
for level in levels {
    for saturation in saturations {
        for hue in 0..<hues {
            let degrees = Double(hue) * 360 / Double(hues)
            let colour = hueColour(degrees)
            let rgb = (0..<3).map { level * ((1 - saturation) + saturation * colour[$0]) * neutral[$0] }
            place(String(format: "hue %.0f sat %.2f level %.2f", degrees, saturation, level), row: row, column: hue, rgb: rgb)
        }
        row += 1
    }
}

let white = 65535.0
let samples = pixels.map { UInt16(max(0, min(white, ($0 * white).rounded()))) }
let frame = RGBFrame(width: width, height: height, samples: samples, blackLevel: 0, whiteLevel: white)
let chart: Data
do {
    chart = try DNG.replacingFrame(of: source, with: frame)
} catch {
    FileHandle.standardError.write("make-chart: \(arguments[1]) cannot carry the chart: \(error)\n".data(using: .utf8)!)
    exit(1)
}
try chart.write(to: URL(fileURLWithPath: arguments[2]))

struct Description: Codable {
    var source: String
    var width: Int
    var height: Int
    var neutral: [Double]
    var surround: Double
    var patches: [Patch]
}
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try encoder.encode(Description(source: URL(fileURLWithPath: arguments[1]).lastPathComponent, width: width, height: height, neutral: neutral, surround: surround, patches: patches))
    .write(to: URL(fileURLWithPath: arguments[3]))
print("chart: \(width)×\(height), \(patches.count) patches, neutral \(neutral.map { String(format: "%.3f", $0) }.joined(separator: " "))")
