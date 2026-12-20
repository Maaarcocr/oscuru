import Foundation
import Observation
import OscuruCore

/// The camera: RAW from one lens at a time, and nothing else. In zero processing (the default) it
/// is single-frame Bayer RAW: Smart HDR, Deep Fusion, night mode and multi-frame merging only ever
/// touch processed photos, and Oscuru asks for the sensor data alone, so none of them run. In
/// ProRAW it is Apple's processed RAW at full size, and the viewfinder zooms anywhere between the
/// lenses: the shot is the lens's whole frame, and the zoom is the crop the photo starts with.
/// Each shot is kept as a DNG and goes into the library as an untouched original.
///
/// The exposure is the photographer's: aperture (where the lens has one), time and ISO are each
/// left to the camera or set by hand, and whatever is set is what is shot. Focus likewise.
///
/// Frames, a feature turned on in Settings, adds one more value in zero processing: at ×8 the
/// camera takes eight RAW frames at one exposure and they are lined up and averaged into one RAW
/// file (`BurstMerge`), for less noise. It is ×1 until the person turns it.
@MainActor
@Observable
public final class Camera {
    public enum Status: Equatable, Sendable {
        case starting
        case ready
        /// The person said no to camera access.
        case denied
        /// No camera on this iPhone hands RAW sensor data to apps.
        case unavailable
    }

    public private(set) var status: Status = .starting
    /// Every lens that can shoot RAW one way or the other.
    public private(set) var lenses: [Lens] = []
    public private(set) var lens: Lens?
    public private(set) var mode: ShootingMode
    /// What the viewfinder shows, counted as the Camera app does (0.5, 1, 2.5, …). In zero processing,
    /// always a lens's own.
    public private(set) var zoom: Double = 1
    /// The thirds grid and the level over the viewfinder. Kept between launches.
    public private(set) var showsGuides: Bool
    /// What is set by hand of the exposure (a value left nil is the camera's), and the compensation
    /// for whatever is left to the camera.
    public private(set) var exposure = ExposureSettings()
    /// The focus set by hand, as a lens position (0 its nearest, 1 its farthest); nil while the camera focuses.
    public private(set) var focusSet: Double?
    /// What the lens in use lets a photographer set.
    public private(set) var limits = ExposureLimits()
    /// What the camera is doing now.
    public private(set) var reading = ExposureReading()
    /// The latest live frame as the instruments read it: its histogram and where it is blown.
    public private(set) var statistics: FrameStatistics?
    /// How far the sensor's picture is turned to stand upright in the viewfinder, in degrees
    /// clockwise: what the instruments' map of the frame needs to lie over it.
    public private(set) var frameRotation: Double = 90
    /// How many RAW frames a shot is averaged from.
    public private(set) var frames = 1
    /// Whether Frames is turned on in Settings.
    public private(set) var framesEnabled: Bool
    /// With more than one frame: how many stops apart they are taken, 0 for all at one exposure.
    /// At ±2 the frames go round the exposure as set, two stops less light and two stops more, so
    /// that together they hold highlights and shadows no one frame could.
    public private(set) var bracket = 0.0
    /// With more than one frame: the seconds left between one and the next, 0 for back to back.
    /// Frames spread over a few seconds hold what moved in the scene, to blur, remove or draw later.
    public private(set) var interval = 0.0
    /// While the frames of a shot are being taken: how many so far, of how many. The phone should be held still.
    public private(set) var burst: (taken: Int, of: Int)?
    /// Goes up as each shot is taken, for the shutter blink and the haptic.
    public private(set) var shots = 0
    /// Shots taken and not yet in the library.
    public private(set) var saving = 0
    /// The latest photo this camera put in the library.
    public private(set) var lastPhotoID: String?
    public var problem: CameraProblem?

    /// In UI tests (and the simulator there is no camera): a still picture stands in for the viewfinder.
    public var simulated: Bool { device.isSimulated }
    @ObservationIgnored public let device: any CaptureDevice
    @ObservationIgnored private let library: Library
    @ObservationIgnored private let store: any KeyValueStore
    /// Counts the exposures asked for, so an answer to an older one never undoes a newer one.
    @ObservationIgnored private var exposureChanges = 0

    public init(library: Library, device: any CaptureDevice, store: any KeyValueStore) {
        self.library = library
        self.device = device
        self.store = store
        showsGuides = store.bool(forKey: Camera.guidesKey)
        framesEnabled = store.bool(forKey: Camera.framesKey)
        mode = ShootingMode(rawValue: store.string(forKey: Camera.modeKey) ?? "") ?? .zero
    }

    public static let exposureRange: ClosedRange<Float> = -3...3
    /// Whether Frames is turned on: Settings writes it, the camera reads it.
    public static let framesKey = "camera.frames"
    public static let frameCounts: [Double] = [1, 2, 4, 8, 16]
    public static let brackets: [Double] = [0, 1, 2, 3]
    public static let intervals: [Double] = [0, 0.5, 1, 2, 4]

    /// The next bracket, or the next interval, round and round: each is one button beside the frames dial.
    public func nextBracket() {
        bracket = Self.brackets[((Self.brackets.firstIndex(of: bracket) ?? 0) + 1) % Self.brackets.count]
    }

    public func nextInterval() {
        interval = Self.intervals[((Self.intervals.firstIndex(of: interval) ?? 0) + 1) % Self.intervals.count]
    }
    private static let modeKey = "camera.mode"
    private static let guidesKey = "camera.guides"

    // MARK: Zoom

    public var canShootProRAW: Bool { lenses.contains(where: \.proRAW) }

    /// The lenses that shoot the way the camera shoots now.
    public var shootingLenses: [Lens] { lenses.filter { mode == .proRAW ? $0.proRAW : $0.bayer } }

    /// The lens the viewfinder's picture comes from: the one in use, once its picture has replaced
    /// the last lens's. Changing lenses takes the camera a moment.
    public private(set) var previewLens: Lens?
    /// While the picture changes from one lens to another, which the viewfinder softens.
    public private(set) var switchingLens = false
    @ObservationIgnored private var lensSwitches = 0

    /// How much closer than the picture it has the viewfinder is: the zoom over the lens that
    /// picture comes from, so a lens change never shows the last lens uncropped. 1 in zero processing.
    public var magnification: Double { mode == .proRAW ? max(1, zoom / (previewLens?.zoom ?? lens?.zoom ?? zoom)) : 1 }

    /// How much closer than the lens in use a shot is framed: the crop it starts with.
    private var framingZoom: Double { mode == .proRAW ? max(1, zoom / (lens?.zoom ?? zoom)) : 1 }

    /// Changes the camera's lens (or mode) with `change`, then, once the new lens's first pictures
    /// have had time to arrive, lets the viewfinder frame them. A later change supersedes this one.
    private func switchLens(to next: Lens, _ change: @escaping @MainActor () async -> Void) {
        guard !device.isSimulated else {
            previewLens = next
            return
        }
        lensSwitches += 1
        let number = lensSwitches
        switchingLens = true
        Task {
            await change()
            device.followRotation()
            frameRotation = device.frameRotation
            try? await Task.sleep(for: .milliseconds(250))
            guard number == lensSwitches else { return }
            previewLens = next
            switchingLens = false
        }
    }

    /// From the widest lens to twice the longest.
    public var zoomRange: ClosedRange<Double> {
        let zooms = shootingLenses.map(\.zoom)
        let low = zooms.min() ?? 1
        return low...max(low, (zooms.max() ?? 1) * 2)
    }

    /// The zooms a tap goes to: each lens's own, and in ProRAW 2 when no lens is near it, as the
    /// Camera app offers.
    public var stops: [Double] {
        var stops = shootingLenses.map(\.zoom)
        if mode == .proRAW, let longest = stops.max(), longest > 2.4, !stops.contains(where: { abs($0 - 2) < 0.4 }) { stops.append(2) }
        return stops.sorted()
    }

    public func setGuides(_ shown: Bool) {
        showsGuides = shown
        store.set(shown, forKey: Camera.guidesKey)
    }

    /// A pinch lands on a stop when it comes close to one.
    public func snapped(_ value: Double) -> Double {
        stops.first { abs($0 / value - 1) < 0.04 } ?? value
    }

    /// Zooms the viewfinder, changing to the longest lens that is no closer than `value`. In zero
    /// processing it goes to the nearest lens's own view.
    public func setZoom(_ value: Double) {
        let usable = shootingLenses
        guard !usable.isEmpty else { return }
        var target = min(max(value, zoomRange.lowerBound), zoomRange.upperBound)
        if mode == .zero, let nearest = usable.min(by: { abs($0.zoom - target) < abs($1.zoom - target) }) {
            target = nearest.zoom
        }
        zoom = target
        let next = usable.last { $0.zoom <= target * 1.001 } ?? usable[0]
        guard next != lens else { return }
        lens = next
        switchLens(to: next) { self.adopt(await self.device.use(lensID: next.id)) }
    }

    /// Changes how the camera shoots. The viewfinder goes back to a lens's own view: this one when
    /// it shoots that way too, otherwise the main lens.
    public func setMode(_ mode: ShootingMode) {
        guard mode != self.mode, mode == .zero || canShootProRAW else { return }
        self.mode = mode
        store.set(mode.rawValue, forKey: Camera.modeKey)
        applyMode()
    }

    private func applyMode() {
        let usable = shootingLenses
        let next = usable.first { $0 == lens } ?? usable.min { abs($0.zoom - 1) < abs($1.zoom - 1) }
        lens = next
        zoom = next?.zoom ?? 1
        guard let next else { return }
        let proRAW = mode == .proRAW
        switchLens(to: next) { self.adopt(await self.device.configure(proRAW: proRAW, lensID: next.id)) }
    }

    /// "0.5", "1", "2.5", "2.7": a zoom as the camera shows it.
    public nonisolated static func zoomText(_ zoom: Double) -> String {
        let rounded = zoom < 0.8 ? 0.5 : (zoom * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }

    // MARK: Starting and stopping

    public func start() async {
        framesEnabled = store.bool(forKey: Camera.framesKey)
        if status == .ready {
            device.start()
            return
        }
        guard await device.requestAccess() else {
            status = .denied
            return
        }
        device.observe(
            reading: { [weak self] reading in Task { @MainActor in self?.reading = reading } },
            statistics: { [weak self] statistics in Task { @MainActor in self?.statistics = statistics } })
        let (lenses, current, limits) = await device.configure()
        guard !lenses.isEmpty else {
            status = .unavailable
            return
        }
        self.lenses = lenses
        self.limits = limits
        lens = current
        previewLens = current
        zoom = current?.zoom ?? 1
        if mode == .proRAW, !canShootProRAW { mode = .zero }
        device.followRotation()
        frameRotation = device.frameRotation
        status = .ready
        if mode == .proRAW { applyMode() }
        device.start()
    }

    public func stop() {
        device.stop()
    }

    // MARK: Controls

    /// Focuses and meters on a point of the viewfinder (in its own coordinates). A focus set by
    /// hand goes back to the camera.
    public func focus(at point: (x: Double, y: Double)) {
        focusSet = nil
        device.focus(at: point)
    }

    /// Exposure compensation, in stops.
    public var exposureBias: Float { Float(exposure.bias) }

    public func setExposureBias(_ bias: Float) {
        let clamped = min(max(bias, Self.exposureRange.lowerBound), Self.exposureRange.upperBound)
        // Third-stops, like a camera dial.
        let stepped = (clamped * 3).rounded() / 3
        guard stepped != exposureBias else { return }
        exposure.bias = Double(stepped)
        device.setExposureBias(stepped)
    }

    /// Whether nothing of the exposure is left to the camera: compensation then has nothing to act
    /// on, and the meter says how far the picture is from what the camera would choose.
    public var isManual: Bool { exposure.isManual(with: limits) }

    /// The values in the line under the viewfinder. Frames only where it is turned on, and only in
    /// zero processing: ProRAW is already Apple's merging of frames.
    public var values: [CameraValue] { [.aperture, .time, .iso, .focus] + (framesEnabled && mode == .zero ? [.frames] : []) }

    public func isSet(_ value: CameraValue) -> Bool {
        switch value {
        case .aperture: return exposure.aperture != nil
        case .time: return exposure.time != nil
        case .iso: return exposure.iso != nil
        case .focus: return focusSet != nil
        case .frames: return frames > 1
        }
    }

    /// Whether this lens lets the value be set at all: most have one aperture.
    public func canSet(_ value: CameraValue) -> Bool {
        switch value {
        case .aperture: return !limits.apertureIsFixed
        case .time, .iso, .frames: return true
        case .focus: return limits.focus
        }
    }

    /// The value as it is now: what is set, or else what the camera is doing.
    public func shown(_ value: CameraValue) -> Double {
        switch value {
        case .aperture: return exposure.aperture ?? reading.aperture
        case .time: return exposure.time ?? reading.time
        case .iso: return exposure.iso ?? reading.iso
        case .focus: return focusSet ?? reading.focus
        case .frames: return Double(frames)
        }
    }

    /// The values its dial stops at, smallest first. Focus has none: it turns smoothly.
    public func stops(_ value: CameraValue) -> [Double] {
        switch value {
        case .aperture: return limits.apertures
        case .time: return limits.times
        case .iso: return limits.isos
        case .focus: return []
        case .frames: return Self.frameCounts
        }
    }

    /// Sets a value by hand, at the stop nearest `amount`; nil hands it back to the camera.
    public func set(_ value: CameraValue, to amount: Double?) {
        if value == .focus {
            let position = amount.map { min(max($0, 0), 1) }
            guard position != focusSet else { return }
            focusSet = position
            device.setFocus(position)
            return
        }
        if value == .frames {
            let count = Int(ExposureScale.nearest(amount ?? 1, in: Self.frameCounts))
            if count != frames { frames = count }
            return
        }
        guard canSet(value) || amount == nil else { return }
        var next = exposure
        let stop = amount.map { ExposureScale.nearest($0, in: stops(value)) }
        switch value {
        case .aperture: next.aperture = stop
        case .time: next.time = stop
        case .iso: next.iso = stop
        case .focus, .frames: break
        }
        guard next != exposure else { return }
        exposure = next
        exposureChanges += 1
        let change = exposureChanges
        Task {
            // Where this lens cannot leave the rest to the camera beside what is set, it holds the
            // rest where it is, and that shows as set; handing a value back then hands back all.
            var applied = await device.apply(next, holding: amount != nil)
            applied.bias = exposure.bias
            if change == exposureChanges, applied != exposure { exposure = applied }
        }
    }

    /// One stop of its dial up or down, for VoiceOver.
    public func step(_ value: CameraValue, by count: Int) {
        if value == .focus {
            set(.focus, to: shown(.focus) + Double(count) * 0.05)
        } else {
            set(value, to: ExposureScale.step(shown(value), by: count, in: stops(value)))
        }
    }

    /// After a change of lens or of mode: what the new lens allows, and the exposure as it took it.
    private func adopt(_ state: LensState) {
        limits = state.limits
        exposureChanges += 1
        var taken = state.exposure
        taken.bias = exposure.bias
        if taken != exposure { exposure = taken }
        focusSet = nil
    }

    /// Takes a picture and puts it in the library. Several can be on their way at once, but the
    /// frames of one shot are taken before the next shot starts.
    public func shoot() {
        guard status == .ready, burst == nil else { return }
        // What the viewfinder showed beyond the lens becomes the crop the photo starts with.
        let framing = framingZoom > 1.001 ? Crop.centered(zoom: framingZoom) : nil
        let proRAW = mode == .proRAW
        let count = values.contains(.frames) ? frames : 1
        saving += 1
        Task {
            defer { saving -= 1 }
            do {
                let file: URL
                /// The frames the file was merged from, and one of them as taken, kept in case the
                /// merged file cannot be opened.
                var shot: (set: FrameSet, frames: [Data])?
                var spare: Data?
                let data: Data
                var viewfinder: Double?
                if count > 1, !device.isSimulated {
                    burst = (0, count)
                    let taken: [TakenFrame]
                    do {
                        taken = try await device.captureBurst(count: count, bracket: bracket, interval: interval) { done in
                            Task { @MainActor in if self.burst != nil { self.burst = (done, count) } }
                        }
                    } catch {
                        burst = nil
                        throw error
                    }
                    burst = nil
                    // The blink and the tap in the hand that say the phone can move again.
                    shots += 1
                    do {
                        let merged = try await Task.detached(priority: .userInitiated) { try Camera.merge(taken) }.value
                        data = merged.data
                        if let set = merged.set {
                            shot = (set, taken.map(\.data))
                            spare = taken[0].data
                        }
                    } catch {
                        // Frames that cannot be merged are still a photo: the first of them.
                        data = taken[0].data
                        problem = .framesFailed
                    }
                } else {
                    let taken = try await device.capture(proRAW: proRAW) {
                        Task { @MainActor in self.shots += 1 }
                    }
                    data = taken.data
                    viewfinder = taken.viewfinder
                }
                file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(device.fileExtension)")
                try data.write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }
                let document: PhotoDocument
                do {
                    document = try await library.add(from: file, framing: framing, viewfinder: viewfinder, shot: shot, opening: true)
                } catch {
                    guard let spare else { throw error }
                    try spare.write(to: file)
                    document = try await library.add(from: file, framing: framing, opening: true)
                    problem = .framesFailed
                }
                lastPhotoID = document.id
            } catch {
                problem = (error as? CameraError)?.problem ?? .other(error.localizedDescription)
            }
        }
    }

    /// Merges the frames of one shot into one DNG, the camera's way (`FrameSet.make`): built on the
    /// sharpest of the first three at the shot's own exposure, every frame lined up with it and
    /// merged in, movement frozen.
    /// The file is that frame's own, with the merged picture in place of its own; `set` describes
    /// the frames, which are kept beside it to be merged another way.
    public nonisolated static func merge(_ taken: [TakenFrame]) throws -> (data: Data, set: FrameSet?) {
        guard taken.count > 1 else { return (taken[0].data, nil) }
        let frames = try taken.map { try DNG.frame(of: $0.data) }
        let shots = taken.map { FrameSet.Shot(time: $0.time, iso: $0.iso, after: max(0, $0.at - taken[0].at)) }
        let made = try FrameSet.make(frames: frames, shots: shots)
        return (try DNG.replacingFrame(of: taken[made.set.merge.base - 1].data, with: made.merged.frame), made.set)
    }
}
