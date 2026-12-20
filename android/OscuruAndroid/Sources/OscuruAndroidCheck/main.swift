import Foundation
import OscuruAndroid
import OscuruCore
import OscuruFlow
import OscuruGPU
import OscuruRaw

/// What the Android app does, headless on Linux (Mesa's software Vulkan): a RAW file added,
/// opened, edited by the played-back assistant, and each version drawn by the real engine.
///
///     swift run OscuruAndroidCheck photo.dng [out-folder]
///
/// OSCURU_WARM_UP=1 runs the launch's warm-up alone, naming each kernel it compiles.
/// OSCURU_PROMPT asks for something else ("Darken the sky": a masked edit; the sky is the top
/// third, standing in for SAM 3.1).
/// OSCURU_RESOURCES=<folder> reads the package's files from <folder>/<module>/..., as the app
/// unpacks them (android/build-swift.sh's assets/oscuru): where SwiftPM's bundles aren't beside the
/// tool, as on a phone through adb.
if let resources = ProcessInfo.processInfo.environment["OSCURU_RESOURCES"] {
    Resources.loader = FolderResources(root: URL(fileURLWithPath: resources, isDirectory: true))
}
/// OSCURU_DEVELOPMENTS=<folder> keeps photos' developments there between runs (DevelopmentStore).
if let folder = ProcessInfo.processInfo.environment["OSCURU_DEVELOPMENTS"] {
    DevelopmentStore.shared = DevelopmentStore(folder: URL(fileURLWithPath: folder, isDirectory: true), version: "check")
}
/// OSCURU_GPU_PROFILE=1 times each render's steps one at a time (GPU.profile); =steps also prints each step.
if let profile = ProcessInfo.processInfo.environment["OSCURU_GPU_PROFILE"] {
    GPU.profile = { print($0) }
    GPU.profileSteps = profile == "steps"
}
/// OSCURU_BENCH=<dng>[:<repeats>] times the developer (see below).
/// OSCURU_TRACE=1 prints each kernel compiled and each run (GPU.trace).
let launched = DispatchTime.now().uptimeNanoseconds
if ProcessInfo.processInfo.environment["OSCURU_TRACE"] != nil {
    GPU.trace = { print("\(String(format: "%8.1f", Double(DispatchTime.now().uptimeNanoseconds - launched) / 1e6)) \($0)") }
}
if ProcessInfo.processInfo.environment["OSCURU_WARM_UP"] != nil {
    // What the app compiles at launch, each kernel by name.
    GPU.trace = { print($0) }
    AndroidEngine().warmUp()
    exit(0)
}
if let match = ProcessInfo.processInfo.environment["OSCURU_MATCH"] {
    // OSCURU_MATCH=<dng>:<viewfinder level>: the shot added to a library as the camera adds it,
    // matched to the viewfinder on the photo as opened there.
    let parts = match.split(separator: ":")
    AndroidEngine.fallbackEncoder = { $0.pixels }
    Library.note = { print($0) }
    let folder = FileManager.default.temporaryDirectory.appending(path: "oscuru-match-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = await Library(root: folder, engine: KeepingEngine(AndroidEngine()))
    let document = try! await library.add(from: URL(fileURLWithPath: String(parts[0])), viewfinder: Double(parts[1])!, opening: true)
    print("baseline exposure added: \(document.info.defaults.baselineExposure ?? 0)")
    exit(0)
}
if let path = ProcessInfo.processInfo.environment["OSCURU_OPEN_TIMES"] {
    // OSCURU_OPEN_TIMES=<dng>: how long reading a file's layout takes (RawSource(data:)), 10 times.
    for (name, options) in [("read", Data.ReadingOptions.mappedIfSafe), ("mapped", .alwaysMapped)] {
        let started = Date()
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: options)
        print(String(format: "open: %@ %d bytes in %.1f ms", name, data.count, Date().timeIntervalSince(started) * 1000))
    }
    let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
    for run in 0..<10 {
        let started = Date()
        _ = try RawSource(data: data)
        print(String(format: "open: run %d in %.1f ms", run, Date().timeIntervalSince(started) * 1000))
    }
    exit(0)
}
if ProcessInfo.processInfo.environment["OSCURU_MICRO_BLOCKED"] != nil {
    try MicroBlocked.run()
    exit(0)
}
if ProcessInfo.processInfo.environment["OSCURU_MICRO"] != nil {
    // OSCURU_MICRO=1: small kernels timed on a work area's size (Micro.swift).
    try Micro.run()
    exit(0)
}
if let compare = ProcessInfo.processInfo.environment["OSCURU_COMPARE"] {
    // OSCURU_COMPARE=<a>:<b>: how two dumped pictures (OSCURU_BENCH_DUMP) differ, in 8-bit levels.
    let files = compare.split(separator: ":").map { try! Data(contentsOf: URL(fileURLWithPath: String($0))) }
    guard files.count == 2, files[0].count == files[1].count else {
        print("compare: the pictures differ in size")
        exit(1)
    }
    var most = 0, differing = 0, total = 0
    files[0].withUnsafeBytes { a in
        files[1].withUnsafeBytes { b in
            for i in 0..<a.count where i % 4 != 3 {
                let d = abs(Int(a[i]) - Int(b[i]))
                if d > 0 { differing += 1 }
                most = max(most, d)
                total += d
            }
        }
    }
    let values = files[0].count / 4 * 3
    print(String(format: "compare: %d of %d values differ (%.4f%%), at most by %d, mean %.6f levels", differing, values, Double(differing) * 100 / Double(values), most, Double(total) / Double(values)))
    exit(0)
}
if let bench = ProcessInfo.processInfo.environment["OSCURU_BENCH"] {
    // OSCURU_BENCH=<dng>[:<repeats>]: the photo opened and drawn as a card (1400) and whole (as
    // Save draws it), each time from a fresh opening, with each run's time and a hash of its pixels
    // (the same hash means the same picture). For timing a change to the developer on a phone.
    let parts = bench.split(separator: ":")
    let url = URL(fileURLWithPath: String(parts[0]))
    let repeats = parts.count > 1 ? Int(parts[1]) ?? 4 : 4
    let engine = AndroidEngine()
    engine.warmUp()
    if ProcessInfo.processInfo.environment["OSCURU_BENCH_SAVE"] != nil {
        // As the app saves: the photo shown first, then drawn whole from the same opening.
        let info = try engine.open(id: "shown", url: url)
        let state = EditingState(defaults: info.defaults)
        _ = try engine.render(id: "shown", state: state, defaults: info.defaults, maxEdge: 1400)
        print("bench: shown")
        let started = Date()
        _ = try engine.render(id: "shown", state: state, defaults: info.defaults, maxEdge: 0)
        print(String(format: "bench: saved in %.0f ms", Date().timeIntervalSince(started) * 1000))
        exit(0)
    }
    // OSCURU_BENCH_EDGES=480,1400,0: other sizes (a shot's thumbnail is 480).
    let edges = ProcessInfo.processInfo.environment["OSCURU_BENCH_EDGES"]?.split(separator: ",").compactMap { Double($0) } ?? [1400.0, 0]
    for edge in edges {
        var times: [Double] = []
        for run in 0..<repeats {
            let id = "bench-\(run)-\(edge)"
            let opening = Date()
            let info = try engine.open(id: id, url: url)
            let opened = Date().timeIntervalSince(opening)
            let started = Date()
            let bitmap = try engine.render(id: id, state: EditingState(defaults: info.defaults), defaults: info.defaults, maxEdge: edge)
            let drawn = Date().timeIntervalSince(started)
            engine.close(id: id)
            var hash: UInt64 = 0xcbf29ce484222325
            bitmap.pixels.withUnsafeBytes { for byte in $0 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 } }
            times.append(drawn)
            if run == 0, let dump = ProcessInfo.processInfo.environment["OSCURU_BENCH_DUMP"] {
                // OSCURU_BENCH_DUMP=<folder>: the first run's pixels, for OSCURU_COMPARE.
                try bitmap.pixels.write(to: URL(fileURLWithPath: dump).appending(path: "edge-\(Int(edge)).rgba"))
            }
            print(String(format: "bench: edge %.0f run %d: opened in %.0f ms, drawn %d×%d in %.0f ms, pixels %016llx", edge, run, opened * 1000, bitmap.width, bitmap.height, drawn * 1000, hash))
        }
        let sorted = times.dropFirst().sorted()
        print(String(format: "bench: edge %.0f median %.0f ms (first run %.0f ms)", edge, (sorted.isEmpty ? times[0] : sorted[sorted.count / 2]) * 1000, times[0] * 1000))
    }
    DevelopmentStore.shared?.settle()
    exit(0)
}
if ProcessInfo.processInfo.environment["OSCURU_GPU_PROBE"] != nil {
    AndroidApp.probeRenderer()
    exit(0)
}
let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: OscuruAndroidCheck photo.dng [out-folder]\n".utf8))
    exit(64)
}
let out = URL(fileURLWithPath: arguments.count > 2 ? arguments[2] : FileManager.default.currentDirectoryPath, isDirectory: true)
let root = FileManager.default.temporaryDirectory.appending(path: "oscuru-android-check-\(UUID().uuidString)")
// Thumbnails are kept, never looked at, here: their bytes need not be a JPEG.
AndroidEngine.fallbackEncoder = { $0.pixels }
/// The top third of any picture as its sky, nothing else.
final class TopThird: Finder, @unchecked Sendable {
    let name = "top third"
    func subject(in picture: FinderPicture) -> ReferenceMatte? { nil }
    func people(in picture: FinderPicture) -> ReferenceMatte? { nil }
    func object(in picture: FinderPicture, points: [[Double]], exclude: [[Double]]) -> ReferenceMatte? { nil }
    func depth(in picture: FinderPicture) -> DepthMap? { nil }
    func sky(in picture: FinderPicture) -> ReferenceMatte? {
        ReferenceMatte(width: 3, height: 3, values: [1, 1, 1, 0, 0, 0, 0, 0, 0])
    }
}
let prompt = ProcessInfo.processInfo.environment["OSCURU_PROMPT"] ?? "Make it cinematic"
let app = AndroidApp(root: root, resources: nil, modelDelay: 0.02, finder: TopThird())
await app.start()

func run(_ request: String) async -> JSONValue {
    let started = Date()
    let answer = JSONValue(text: await app.answer(request)) ?? .null
    let focus = answer["tree"].map { tree -> String in
        var node = tree
        while let child = node["child"], child != .null { node = child }
        return node["name"]?.stringValue ?? "?"
    } ?? "?"
    print(String(format: "%-70@ ok=%@ focus=%@ %.2fs", request as NSString, String(describing: answer["ok"]?.boolValue ?? false), focus, Date().timeIntervalSince(started)))
    if answer["ok"]?.boolValue != true { print("  error:", answer["error"]?.stringValue ?? "") }
    return answer
}

_ = await run(#"{"do": {"action": "addFromFiles"}}"#)
_ = await run(JSONValue.object(["do": ["action": "pick", "arguments": ["paths": [.string(arguments[1])]]]]).text())
let added = await run(#"{"settle": {"timeout": 600}}"#)
print("after adding:", added["tree"]?["child"]?["state"]?.text() ?? "")
_ = await run(#"{"do": {"action": "type", "arguments": {"text": "\#(prompt)"}}}"#)
_ = await run(#"{"do": {"action": "send"}}"#)
let home = await run(#"{"ls": {}}"#)
print("home:", home["tree"]?["child"]?["state"]?.text() ?? "")
let settled = await run(#"{"settle": {"timeout": 600}}"#)

var node = settled["tree"] ?? .null
while let child = node["child"], child != .null { node = child }
print("conversation:", node["state"]?["turns"]?.text() ?? "")
print("changes:", node["state"]?["changes"]?.text() ?? "")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (index, turn) in (node["state"]?["turns"]?.arrayValue ?? []).enumerated() {
    guard let id = turn["id"]?.stringValue else { continue }
    let started = Date()
    guard let bitmap = await app.picture(turn: id, edge: 1400) else {
        print("turn \(index): no picture")
        continue
    }
    // A PPM: no encoder needed to look at it.
    var ppm = Data("P6\n\(bitmap.width) \(bitmap.height)\n255\n".utf8)
    ppm.reserveCapacity(bitmap.width * bitmap.height * 3 + 20)
    bitmap.pixels.withUnsafeBytes { p in
        for i in 0..<(bitmap.width * bitmap.height) { ppm.append(contentsOf: [p[i * 4], p[i * 4 + 1], p[i * 4 + 2]]) }
    }
    let file = out.appending(path: "turn-\(index).ppm")
    try ppm.write(to: file)
    print(String(format: "turn %d (%@): %dx%d in %.2fs -> %@", index, turn["kind"]?.stringValue ?? "", bitmap.width, bitmap.height, Date().timeIntervalSince(started), file.path))
}
try? FileManager.default.removeItem(at: root)
