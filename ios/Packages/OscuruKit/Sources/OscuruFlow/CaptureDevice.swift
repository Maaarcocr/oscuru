import Foundation
import OscuruCore

/// A lens the camera can shoot RAW with, labelled the way the Camera app labels it ("0.5", "1", "3"),
/// and the ways it can shoot.
public struct Lens: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let zoom: Double
    /// Single-frame Bayer RAW.
    public var bayer = true
    /// Apple ProRAW.
    public var proRAW = false

    public init(id: String, label: String, zoom: Double, bayer: Bool = true, proRAW: Bool = false) {
        self.id = id
        self.label = label
        self.zoom = zoom
        self.bayer = bayer
        self.proRAW = proRAW
    }
}

/// A value of the camera the person can set by hand, or leave to the camera.
public enum CameraValue: String, CaseIterable, Identifiable, Codable, Sendable {
    case aperture, time, iso, focus
    /// How many RAW frames are averaged into the shot: one, unless the person asks for more.
    case frames

    public var id: String { rawValue }
}

/// How the camera shoots, as the person chooses.
public enum ShootingMode: String, Codable, Sendable {
    /// Single-frame Bayer RAW: the sensor's data with nothing done to it, each lens at its own zoom.
    case zero
    /// Apple ProRAW: a linear DNG Apple has already merged and cleaned, at the sensor's full size,
    /// so a shot can be framed at any zoom between the lenses.
    case proRAW
}

/// What a change of lens or of mode leaves the camera with.
public struct LensState: Sendable {
    public var limits = ExposureLimits()
    /// The exposure in force: what was set, as far as the new lens can take it.
    public var exposure = ExposureSettings()

    public init(limits: ExposureLimits = ExposureLimits(), exposure: ExposureSettings = ExposureSettings()) {
        self.limits = limits
        self.exposure = exposure
    }
}

/// One RAW frame as the camera gave it: its DNG, the exposure it says it was taken at (0 where it
/// does not say), and when, in seconds on the camera's clock.
/// One shot as the camera took it.
public struct TakenShot: Sendable {
    /// The file's contents.
    public var data: Data
    /// How bright the viewfinder showed the scene as it was taken, its median luma (0 to 1, as
    /// encoded), for a camera whose RAW files sit below what it shows: the photo opens as bright
    /// (`ViewfinderMatch`). Nil where the file's own brightness is right.
    public var viewfinder: Double?

    public init(data: Data, viewfinder: Double? = nil) {
        self.data = data
        self.viewfinder = viewfinder
    }
}

public struct TakenFrame: Sendable {
    public var data: Data
    public var time: Double
    public var iso: Double
    public var at: Double

    public init(data: Data, time: Double, iso: Double, at: Double) {
        self.data = data
        self.time = time
        self.iso = iso
        self.at = at
    }
}

/// The phone's camera, as the platform drives it: the capture session, the lenses, the exposure
/// the hardware takes and the frames it delivers. Everything the person decides (which lens,
/// what is set by hand, how many frames) is `Camera`'s; the device does what it is told and says
/// what it did.
@MainActor
public protocol CaptureDevice: AnyObject {
    /// A still picture stands in for the viewfinder: no camera here (the simulator, tests).
    var isSimulated: Bool { get }
    /// The kind of file a shot is ("dng"; a simulated camera's sample may be a "jpg").
    var fileExtension: String { get }
    /// How far the sensor's picture is turned to stand upright in the viewfinder, in degrees clockwise.
    var frameRotation: Double { get }
    /// Asks for camera access if it has not been decided. False when the person said no.
    func requestAccess() async -> Bool
    /// Where to report what the camera is doing (several times a second while it runs) and what
    /// a live frame measured. Called before `configure`.
    func observe(reading: @escaping @Sendable (ExposureReading) -> Void, statistics: @escaping @Sendable (FrameStatistics) -> Void)
    /// Sets up and finds the lenses that shoot RAW, widest first, and the one it starts on.
    func configure() async -> ([Lens], Lens?, ExposureLimits)
    func use(lensID: String) async -> LensState
    func configure(proRAW: Bool, lensID: String) async -> LensState
    func start()
    func stop()
    /// Focuses and meters on a point of the viewfinder, in the viewfinder's own coordinates.
    func focus(at point: (x: Double, y: Double))
    /// A lens position held by hand, or nil for the camera's own focus.
    func setFocus(_ position: Double?)
    func setExposureBias(_ bias: Float)
    /// Applies what is set; returns what the lens took (it may hold the rest at current values).
    func apply(_ exposure: ExposureSettings, holding: Bool) async -> ExposureSettings
    /// The viewfinder follows the lens in use and which way up the phone is.
    func followRotation()
    /// One shot. `didCapture` once the shutter has closed.
    func capture(proRAW: Bool, didCapture: @escaping @Sendable () -> Void) async throws -> TakenShot
    /// A shot of several frames at one focus: `progress` with how many so far.
    func captureBurst(count: Int, bracket: Double, interval: Double, progress: @escaping @Sendable (Int) -> Void) async throws -> [TakenFrame]
}

/// What went wrong with a shot, for the camera to say.
public enum CameraProblem: Equatable, Sendable {
    /// The lens in use did not offer Bayer RAW.
    case noRAW
    case failed
    /// Frames that could not be merged: the shot is the first of them.
    case framesFailed
    case other(String)
}

public enum CameraError: Error {
    /// The lens in use did not offer Bayer RAW.
    case noRAW
    case noPhoto

    public var problem: CameraProblem { self == .noRAW ? .noRAW : .failed }
}
