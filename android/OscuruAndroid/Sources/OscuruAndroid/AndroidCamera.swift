import Foundation
import OscuruCore
import OscuruFlow

/// The phone's camera, as the application's `Camera` drives it, run by Kotlin (`RawCamera.kt`) through
/// Camera2: each step is a host call (`"call": "camera"`). Zero processing only: Android has no
/// ProRAW, so every shot is the sensor's Bayer RAW as a DNG.
@MainActor
public final class AndroidCamera: CaptureDevice {
    public private(set) var frameRotation: Double = 90
    private var watching: Task<Void, Never>?

    public init() {}

    /// Sets a shot's DNG as bright as the viewfinder showed it (`AndroidEngine.matchingBrightness`); set by AndroidApp.
    nonisolated(unsafe) public static var matchBrightness: (@Sendable (Data, Double) -> Data)?

    public var isSimulated: Bool { false }
    public var fileExtension: String { "dng" }

    private func call(_ step: String, _ values: [String: JSONValue] = [:]) async throws -> HostCalls.Reply {
        try await HostCalls.shared.once(values.merging(["call": .string("camera"), "step": .string(step)]) { $1 })
    }

    /// A step whose answer nothing waits for.
    private func send(_ step: String, _ values: [String: JSONValue] = [:]) {
        Task { _ = try? await call(step, values) }
    }

    public func requestAccess() async -> Bool {
        (try? await call("access"))?.json["allowed"] == .bool(true)
    }

    public func observe(reading: @escaping @Sendable (ExposureReading) -> Void, statistics: @escaping @Sendable (FrameStatistics) -> Void) {
        watching?.cancel()
        let replies = HostCalls.shared.stream(["call": .string("camera"), "step": .string("observe")])
        watching = Task.detached {
            do {
                for try await reply in replies {
                    if let values = reply.json["reading"]?.objectValue {
                        func value(_ key: String) -> Double { values[key]?.doubleValue ?? 0 }
                        reading(ExposureReading(
                            aperture: value("aperture"), time: value("time"), iso: value("iso"), offset: value("offset"), focus: value("focus")))
                    } else if let frame = reply.json["statistics"]?.objectValue, let body = reply.body {
                        if let measured = Self.measure(frame, body) { statistics(measured) }
                    }
                }
            } catch {}
        }
    }

    /// A live frame's luma plane, then its chroma (Cb and Cr side by side), as Kotlin sends them.
    nonisolated private static func measure(_ frame: [String: JSONValue], _ body: Data) -> FrameStatistics? {
        func int(_ key: String) -> Int { Int(frame[key]?.doubleValue ?? 0) }
        let width = int("width"), height = int("height"), lumaBytes = int("lumaBytes")
        guard width > 0, height > 0, lumaBytes > 0, body.count > lumaBytes else { return nil }
        return body.withUnsafeBytes { bytes in
            FrameStatistics.measure(
                luma: bytes.baseAddress!, lumaRowBytes: int("lumaRow"), chroma: bytes.baseAddress! + lumaBytes, chromaRowBytes: int("chromaRow"),
                width: width, height: height, fullRange: true)
        }
    }

    private static func limits(_ json: [String: JSONValue]?) -> ExposureLimits {
        guard let json else { return ExposureLimits() }
        func range(_ key: String, _ fallback: ClosedRange<Double>) -> ClosedRange<Double> {
            let values = json[key]?.arrayValue?.compactMap(\.doubleValue) ?? []
            guard let low = values.min(), let high = values.max() else { return fallback }
            return low...high
        }
        let apertures = json["apertures"]?.arrayValue?.compactMap(\.doubleValue) ?? []
        return ExposureLimits(
            aperture: range("apertures", 1.8...1.8), apertureStops: apertures.count > 1 ? apertures : [],
            time: range("times", (1.0 / 8000)...1), iso: range("isos", 50...3200), focus: json["focus"] != .bool(false))
    }

    private static func exposure(_ json: [String: JSONValue]?) -> ExposureSettings {
        ExposureSettings(time: json?["time"]?.doubleValue, iso: json?["iso"]?.doubleValue)
    }

    public func configure() async -> ([Lens], Lens?, ExposureLimits) {
        guard let reply = try? await call("configure") else { return ([], nil, ExposureLimits()) }
        let lenses = (reply.json["lenses"]?.arrayValue ?? []).compactMap { value -> Lens? in
            guard let lens = value.objectValue, let id = lens["id"]?.stringValue else { return nil }
            return Lens(id: id, label: lens["label"]?.stringValue ?? "1", zoom: lens["zoom"]?.doubleValue ?? 1)
        }
        frameRotation = reply.json["rotation"]?.doubleValue ?? 90
        let current = lenses.first { $0.id == reply.json["lens"]?.stringValue }
        return (lenses, current, Self.limits(reply.json["limits"]?.objectValue))
    }

    public func use(lensID: String) async -> LensState {
        guard let reply = try? await call("use", ["lens": .string(lensID)]) else { return LensState() }
        return LensState(limits: Self.limits(reply.json["limits"]?.objectValue), exposure: Self.exposure(reply.json["exposure"]?.objectValue))
    }

    /// No ProRAW here: the lens as it is.
    public func configure(proRAW: Bool, lensID: String) async -> LensState { await use(lensID: lensID) }

    public func start() { send("start") }
    public func stop() { send("stop") }

    /// A point of the viewfinder, 0…1 across and down.
    public func focus(at point: (x: Double, y: Double)) {
        send("focusAt", ["x": .number(point.x), "y": .number(point.y)])
    }

    public func setFocus(_ position: Double?) {
        send("focus", ["position": position.map { .number($0) } ?? .null])
    }

    public func setExposureBias(_ bias: Float) {
        send("bias", ["bias": .number(Double(bias))])
    }

    /// Camera2 has no ISO left to the camera beside a time set by hand, or the other way round: a
    /// value set holds the other where it is, and that shows as set.
    public func apply(_ exposure: ExposureSettings, holding: Bool) async -> ExposureSettings {
        let values: [String: JSONValue] = [
            "time": exposure.time.map { .number($0) } ?? .null, "iso": exposure.iso.map { .number($0) } ?? .null, "holding": .bool(holding),
        ]
        guard let reply = try? await call("apply", values) else { return exposure }
        var applied = Self.exposure(reply.json)
        applied.bias = exposure.bias
        return applied
    }

    public func followRotation() {}

    public func capture(proRAW: Bool, didCapture: @escaping @Sendable () -> Void) async throws -> Data {
        var shutter = false
        for try await reply in HostCalls.shared.stream(["call": .string("camera"), "step": .string("capture")]) {
            if reply.json["shutter"] == .bool(true) {
                shutter = true
                didCapture()
            } else if let data = reply.body {
                if !shutter { didCapture() }
                if let shown = reply.json["viewfinder"]?.doubleValue, let match = Self.matchBrightness {
                    return await Task.detached { match(data, shown) }.value
                }
                return data
            }
        }
        throw CameraError.noPhoto
    }

    public func captureBurst(count: Int, bracket: Double, interval: Double, progress: @escaping @Sendable (Int) -> Void) async throws -> [TakenFrame] {
        let call: [String: JSONValue] = [
            "call": .string("camera"), "step": .string("burst"), "count": .number(Double(count)), "bracket": .number(bracket),
            "interval": .number(interval),
        ]
        var frames: [TakenFrame] = []
        for try await reply in HostCalls.shared.stream(call) {
            guard let data = reply.body else { continue }
            frames.append(TakenFrame(
                data: data, time: reply.json["time"]?.doubleValue ?? 0, iso: reply.json["iso"]?.doubleValue ?? 0, at: reply.json["at"]?.doubleValue ?? 0))
            progress(frames.count)
        }
        guard !frames.isEmpty else { throw CameraError.noPhoto }
        return frames
    }
}
