import AVFoundation
import CoreGraphics
import Foundation
import OscuruCore
import OscuruFlow
import UIKit

/// The iPhone's camera, as the application's `Camera` drives it: the capture session
/// (`CaptureService`), the viewfinder's layer, and which way the phone is held.
@MainActor
final class PhoneCamera: CaptureDevice {
    let service = CaptureService()
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private(set) var frameRotation: Double = 90
    /// The viewfinder: where taps are, and kept upright.
    weak var previewLayer: AVCaptureVideoPreviewLayer? {
        didSet { followRotation() }
    }

    var isSimulated: Bool { false }
    var fileExtension: String { "dng" }

    func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    func observe(reading: @escaping @Sendable (ExposureReading) -> Void, statistics: @escaping @Sendable (FrameStatistics) -> Void) {
        service.onReading = reading
        service.onStatistics = statistics
    }

    func configure() async -> ([Lens], Lens?, ExposureLimits) { await service.configure() }
    func use(lensID: String) async -> LensState { await service.use(lensID: lensID) }
    func configure(proRAW: Bool, lensID: String) async -> LensState { await service.configure(proRAW: proRAW, lensID: lensID) }
    func start() { service.start() }
    func stop() { service.stop() }

    /// A point of the viewfinder, in its layer's coordinates.
    func focus(at point: (x: Double, y: Double)) {
        guard let previewLayer else { return }
        service.focus(at: previewLayer.captureDevicePointConverted(fromLayerPoint: CGPoint(x: point.x, y: point.y)))
    }

    func setFocus(_ position: Double?) { service.setFocus(position) }
    func setExposureBias(_ bias: Float) { service.setExposureBias(bias) }
    func apply(_ exposure: ExposureSettings, holding: Bool) async -> ExposureSettings { await service.apply(exposure, holding: holding) }

    /// Keeps the viewfinder upright and records which way the phone was held in each shot.
    func followRotation() {
        guard let previewLayer, let device = service.currentDevice else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotation = coordinator
        frameRotation = Double(coordinator.videoRotationAngleForHorizonLevelPreview)
        if let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(coordinator.videoRotationAngleForHorizonLevelPreview) {
            connection.videoRotationAngle = coordinator.videoRotationAngleForHorizonLevelPreview
        }
    }

    private var angle: CGFloat { rotation?.videoRotationAngleForHorizonLevelCapture ?? 90 }

    func capture(proRAW: Bool, didCapture: @escaping @Sendable () -> Void) async throws -> TakenShot {
        TakenShot(data: try await service.capture(rotationAngle: angle, proRAW: proRAW, didCapture: didCapture))
    }

    func captureBurst(count: Int, bracket: Double, interval: Double, progress: @escaping @Sendable (Int) -> Void) async throws -> [TakenFrame] {
        try await service.captureBurst(count: count, bracket: bracket, interval: interval, rotationAngle: angle, progress: progress)
    }
}

/// In UI tests and the simulator, where there is no camera: three lenses, one with an aperture
/// to set, and the sample photo standing in for the viewfinder and for every shot.
@MainActor
final class StandInCamera: CaptureDevice {
    var isSimulated: Bool { true }
    var fileExtension: String { "jpg" }
    var frameRotation: Double { 0 }

    func requestAccess() async -> Bool { true }

    func observe(reading: @escaping @Sendable (ExposureReading) -> Void, statistics: @escaping @Sendable (FrameStatistics) -> Void) {
        reading(ExposureReading(aperture: 1.8, time: 1.0 / 125, iso: 80, offset: 0, focus: 0.7))
        Task.detached {
            if let measured = UITesting.sampleStatistics() { statistics(measured) }
        }
    }

    func configure() async -> ([Lens], Lens?, ExposureLimits) {
        let lenses = [
            Lens(id: "0.5", label: "0.5", zoom: 0.5, proRAW: true), Lens(id: "1", label: "1", zoom: 1, proRAW: true),
            Lens(id: "3", label: "3", zoom: 3, proRAW: true),
        ]
        return (lenses, lenses[1], ExposureLimits(aperture: 1.5...4, apertureStops: [1.5, 2, 2.8, 4], time: (1.0 / 8000)...1, iso: 50...6400))
    }

    func use(lensID: String) async -> LensState { LensState(limits: ExposureLimits(aperture: 1.5...4, apertureStops: [1.5, 2, 2.8, 4], time: (1.0 / 8000)...1, iso: 50...6400)) }
    func configure(proRAW: Bool, lensID: String) async -> LensState { await use(lensID: lensID) }
    func start() {}
    func stop() {}
    func focus(at point: (x: Double, y: Double)) {}
    func setFocus(_ position: Double?) {}
    func setExposureBias(_ bias: Float) {}
    func apply(_ exposure: ExposureSettings, holding: Bool) async -> ExposureSettings { exposure }
    func followRotation() {}

    func capture(proRAW: Bool, didCapture: @escaping @Sendable () -> Void) async throws -> TakenShot {
        didCapture()
        guard let sample = UITesting.samplePhoto() else { throw CameraError.noRAW }
        defer { try? FileManager.default.removeItem(at: sample) }
        return TakenShot(data: try Data(contentsOf: sample))
    }

    func captureBurst(count: Int, bracket: Double, interval: Double, progress: @escaping @Sendable (Int) -> Void) async throws -> [TakenFrame] {
        throw CameraError.noPhoto
    }
}
