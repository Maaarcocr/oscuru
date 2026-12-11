import Foundation
import OscuruCore

/// The renderer's cases: what the app draws, at the sizes it draws them, of made-up photos as large
/// as the phone's own RAW files (`PatternSource`), the photo as opened and edited the way the
/// assistant often edits one. A picture's plan is made once per edit, so it is timed as a case of
/// its own, and the pictures time the rendering alone. The photo's developments are kept as the
/// app keeps them (`KeptDevelopments`): what is timed is drawing it again after an edit.
extension Benchmark {
    /// A picture the app asks for, said plainly enough for another library to draw the same.
    public struct Scene: Sendable {
        public var name: String
        /// The photo's size.
        public var width: Int
        public var height: Int
        /// The edit (`Benchmark.edit`), or the photo as opened.
        public var edited: Bool
        /// The long edge of the picture (0: full size), and the part of the frame shown.
        public var maxEdge: Double
        public var region: FrameRegion?
        /// A full-size export, rendered in tiles.
        public var export: Bool

        public init(name: String, width: Int, height: Int, edited: Bool, maxEdge: Double, region: FrameRegion? = nil, export: Bool = false) {
            self.name = name
            self.width = width
            self.height = height
            self.edited = edited
            self.maxEdge = maxEdge
            self.region = region
            self.export = export
        }
    }

    /// The pictures the app draws most: a conversation card and the full screen, the model's
    /// picture, a style's tile, a zoom to 100 %, and exports. `sensor` is the phone's RAW size
    /// (an iPhone's Bayer RAW is 4224 × 3024); `large`, a ProRAW file at the sensor's full size.
    public static func scenes(sensor: (width: Int, height: Int) = (4224, 3024), large: (width: Int, height: Int)? = (8064, 6048)) -> [Scene] {
        let (w, h) = sensor
        var scenes = [
            Scene(name: "Conversation card (1400 px), as opened", width: w, height: h, edited: false, maxEdge: 1400),
            Scene(name: "Conversation card (1400 px), edited", width: w, height: h, edited: true, maxEdge: 1400),
            Scene(name: "Full screen (2048 px), edited", width: w, height: h, edited: true, maxEdge: 2048),
            Scene(name: "The model's picture (1024 px), edited", width: w, height: h, edited: true, maxEdge: 1024),
            Scene(name: "A style's tile (360 px), edited", width: w, height: h, edited: true, maxEdge: 360),
            Scene(
                name: "Zoom to 100 % (1024 × 1024), edited", width: w, height: h, edited: true, maxEdge: 0,
                region: FrameRegion(x: 0.3, y: 0.5, width: 1024 / Double(w) / 0.94, height: 1024 / Double(h) / 0.95)),
            Scene(name: "Export, \(megapixels(w, h)) MP, edited", width: w, height: h, edited: true, maxEdge: 0, export: true),
        ]
        if let (lw, lh) = large {
            scenes.append(Scene(name: "Full screen (2048 px) of \(megapixels(lw, lh)) MP, edited", width: lw, height: lh, edited: true, maxEdge: 2048))
            scenes.append(Scene(name: "Export, \(megapixels(lw, lh)) MP, edited", width: lw, height: lh, edited: true, maxEdge: 0, export: true))
        }
        return scenes
    }

    static func megapixels(_ width: Int, _ height: Int) -> Int { Int((Double(width * height) / 1e6).rounded()) }

    /// The photo's white balance as the camera saw it: the defaults a RAW opens with.
    public static let defaults = PhotoDefaults(temperature: 5200, tint: 4)

    /// The edit timed: what the assistant often does to a landscape with a person in it. Light and
    /// colour all over, detail, a straightened crop, a vignette, grain and halation, and three
    /// local adjustments (the sky through a gradient, the subject snapped to its edges, and the
    /// light tones in an ellipse).
    public static func edit() throws -> EditingState {
        var state = EditingState(defaults: defaults)
        try state.set([
            "Exposure2012": 0.35, "Contrast2012": 18, "Highlights2012": -55, "Shadows2012": 35, "Whites2012": 8, "Blacks2012": -12,
            "Texture": 12, "Clarity2012": 20, "Dehaze": 8, "Vibrance": 22, "Saturation": -4, "Temperature": 5600, "Tint": 6,
            "HueAdjustmentOrange": -4, "SaturationAdjustmentOrange": -8, "LuminanceAdjustmentOrange": 6, "SaturationAdjustmentBlue": -15,
            "LuminanceAdjustmentBlue": -10, "SaturationAdjustmentGreen": -20, "ParametricShadows": 6, "ParametricHighlights": -8,
            "SplitToningShadowHue": 210, "SplitToningShadowSaturation": 12, "SplitToningHighlightHue": 40, "SplitToningHighlightSaturation": 10,
            "Sharpness": 30, "LuminanceSmoothing": 10, "PostCropVignetteAmount": -18, "GrainAmount": 18, "GrainSize": 25, "GrainFrequency": 50,
            "HalationAmount": 25, "HalationRadius": 30, "HalationThreshold": 70,
        ])
        state.crop.x = 0.03
        state.crop.y = 0.02
        state.crop.width = 0.94
        state.crop.height = 0.95
        state.crop.angle = 1.5
        try state.setLocal(
            name: "sky",
            settings: [
                "mask": ["area": ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.45]]],
                "settings": ["LocalExposure2012": -0.4, "LocalHighlights2012": -30, "LocalSaturation": 15],
            ])
        try state.setLocal(
            name: "subject",
            settings: [
                "mask": ["area": ["type": "subject"], "refine": 0.5],
                "settings": ["LocalExposure2012": 0.25, "LocalClarity2012": -15, "LocalTemperature": 5],
            ])
        try state.setLocal(
            name: "light",
            settings: [
                "mask": ["area": ["type": "radial", "x": 0.6, "y": 0.4, "width": 0.7, "height": 0.6, "feather": 0.8], "luminance": ["from": 0.4, "to": 1]],
                "settings": ["LocalExposure2012": 0.15, "LocalWhites2012": 10],
            ])
        return state
    }

    /// Adds a case for what drawing any picture costs before any work on it, at each of `sizes`
    /// and in each of `ways`: a picture of that size already on the graphics processor, 8-bit,
    /// read back (the work handed over, waited for, its pixels copied out), with `apple` readying
    /// the same with Apple's library when given (a picture of one colour drawn and read back).
    public func addRoundTrips(
        sizes: [(width: Int, height: Int)] = [(1, 1), (1400, 1013)], ways: [RoundTripWay] = RoundTripWay.compared,
        apple: ((Int, Int) throws -> () throws -> Void)? = nil
    ) {
        for (width, height) in sizes {
            let named = width * height == 1 ? "One pixel read back" : "A picture of \(width) × \(height) read back (8-bit)"
            for way in ways {
                add(
                    Case(
                        group: "Round trip", name: way.name.isEmpty ? named : "\(named), \(way.name)",
                        ours: { [gpu = self.gpu] in
                            let texture = try gpu.texture(width: width, height: height, format: .rgba8Unorm, label: "round trip")
                            let pixels = [UInt8](repeating: 160, count: width * height * 4)
                            try pixels.withUnsafeBytes { try gpu.write($0, rowBytes: width * 4, to: texture) }
                            return {
                                try GPU.$runWays.withValue(way.ways) {
                                    var commands = Commands()
                                    let readback = commands.read(texture)
                                    try gpu.run(commands, label: "round trip")
                                    guard readback.data.count == width * height * 4 else { throw GPUError.invalid("the picture read back is the wrong size") }
                                }
                            }
                        },
                        apple: way.withApple ? apple.map { ready in { try ready(width, height) } } : nil))
            }
        }
    }

    /// The plan the engine makes for a scene's state: a RAW from the phone's camera.
    public static func plan(_ state: EditingState, width: Int, height: Int, space: RenderPlan.Output.Space = .displayP3) -> RenderPlan {
        RenderPlan(state: state, defaults: defaults, aspect: Double(width) / Double(height), camera: "Apple", output: RenderPlan.Output(space: space))
    }

    /// Adds a case for each scene, with `apple` readying the same picture with Apple's library
    /// when given (from the scene and the plan Oscuru draws it with, for its sizes), and one for
    /// making the edit's plan.
    public func addRenderer(_ renderer: Renderer, scenes: [Scene], apple: ((Scene, RenderPlan) throws -> () throws -> Void)? = nil) {
        // Plans by state and size, made once for the cases that share them.
        let plans = PlanCache()
        for scene in scenes {
            add(
                Case(
                    group: "Renderer", name: scene.name,
                    ours: {
                        // Without the textures earlier cases left, so the memory it holds is its own;
                        // its untimed first run leaves what the timed ones take over, as a photo's
                        // first picture does for the next.
                        renderer.letGo()
                        let source = KeptDevelopments(PatternSource(width: scene.width, height: scene.height))
                        let plan = try plans.plan(edited: scene.edited, width: scene.width, height: scene.height)
                        // The subject as Vision finds it: a matte the size of the picture it looked at.
                        let long = Swift.max(scene.width, scene.height)
                        let subject = PatternSource.subject(width: scene.width * 1024 / long, height: scene.height * 1024 / long)
                        let mattes = PhotoMattes(found: { $0 == "subject" || $0 == "people" ? subject : nil })
                        return {
                            if scene.export {
                                let size = plan.renderSize(sourceWidth: source.width, sourceHeight: source.height, maxEdge: 0)
                                var canvas = Data(count: size.width * size.height * 4)
                                try canvas.withUnsafeMutableBytes { (memory: UnsafeMutableRawBufferPointer) -> Void in
                                    _ = try renderer.renderTiles(plan, source: source, size: size, mattes: mattes) { rect, pixels in
                                        pixels.withUnsafeBytes { (tile: UnsafeRawBufferPointer) in
                                            for row in 0..<rect.height {
                                                (memory.baseAddress! + ((rect.y + row) * size.width + rect.x) * 4)
                                                    .copyMemory(from: tile.baseAddress! + row * rect.width * 4, byteCount: rect.width * 4)
                                            }
                                        }
                                    }
                                }
                            } else {
                                _ = try renderer.picture(plan, source: source, maxEdge: scene.maxEdge, region: scene.region, mattes: mattes)
                            }
                        }
                    },
                    apple: apple.map { ready in { try ready(scene, try plans.plan(edited: scene.edited, width: scene.width, height: scene.height)) } }))
        }
        add(
            Case(
                group: "Renderer", name: "Making the plan of the edit (processor)",
                ours: {
                    let state = try Benchmark.edit()
                    return { _ = Benchmark.plan(state, width: 4224, height: 3024) }
                }))
    }
}

/// Plans made once for the cases that share them.
private final class PlanCache: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [String: RenderPlan] = [:]

    func plan(edited: Bool, width: Int, height: Int) throws -> RenderPlan {
        let key = "\(edited) \(width) \(height)"
        if let known = lock.withLock({ made[key] }) { return known }
        let state = edited ? try Benchmark.edit() : EditingState(defaults: Benchmark.defaults)
        let plan = Benchmark.plan(state, width: width, height: height)
        lock.withLock { made[key] = plan }
        return plan
    }
}

/// A way of finishing runs that the round trips compare (`RunWays`), named after the case's name,
/// with Apple's library taking turns with it, or alone (nothing else run between its runs).
public struct RoundTripWay: Sendable {
    public var name: String
    public var ways: RunWays
    public var withApple: Bool

    public init(name: String, ways: RunWays, withApple: Bool) {
        self.name = name
        self.ways = ways
        self.withApple = withApple
    }

    /// The app's own ways (no name), beside Apple's library and alone; then the others before them.
    public static let compared: [RoundTripWay] = [
        RoundTripWay(name: "", ways: RunWays(), withApple: true),
        RoundTripWay(name: "alone", ways: RunWays(), withApple: false),
        RoundTripWay(name: "copied into a new buffer, WebGPU's wait", ways: RunWays(readback: .newBuffer, pollsFinely: false), withApple: true),
        RoundTripWay(name: "copied into a new buffer, WebGPU's wait, alone", ways: RunWays(readback: .newBuffer, pollsFinely: false), withApple: false),
        RoundTripWay(name: "copied into a kept buffer, WebGPU's wait", ways: RunWays(readback: .keptBuffer, pollsFinely: false), withApple: true),
        RoundTripWay(name: "copied into a kept buffer, asked finely", ways: RunWays(readback: .keptBuffer, pollsFinely: true), withApple: true),
    ]
}
