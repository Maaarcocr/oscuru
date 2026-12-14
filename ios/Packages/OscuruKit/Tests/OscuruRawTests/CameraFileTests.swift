import CUnpack
import Foundation
import RawTestFiles
import Testing

@testable import OscuruCore
@testable import OscuruGPU
@testable import OscuruRaw

extension RawSourceTests {
    @Test func secondCameraInsetFramesTheRecommendedImageWithoutTrimmingIt() throws {
        var sensor = OscuruSensor()
        sensor.width = 4640
        sensor.height = 3472
        sensor.white = 4095
        sensor.cfa = (0, 1, 1, 2)
        sensor.whiteBalance = (2, 1, 1.5)
        sensor.xyzToCamera = (1, 0, 0, 0, 1, 0, 0, 0, 1)
        sensor.orientation = 1
        sensor.cropX = 8
        sensor.cropY = 8
        sensor.cropWidth = 4608
        sensor.cropHeight = 3456
        sensor.frameX = 8
        sensor.frameY = 200
        sensor.frameWidth = 4608
        sensor.frameHeight = 3072
        let facts = try RawDeveloper.layout(CameraFile.describe(sensor)).facts
        let frame = try #require(facts.photoDefaults.framing)
        #expect(facts.width == 4608 && facts.height == 3456)
        #expect(frame.x == 0 && frame.width == 1)
        #expect(abs(frame.y * 3456 - 192) < 1e-8)
        #expect(abs(frame.height * 3456 - 3072) < 1e-8)
        for invalid: Int32 in [-1, 7, 9, .max] {
            sensor.frameX = invalid
            let whole = try RawDeveloper.layout(CameraFile.describe(sensor)).facts
            #expect(whole.photoDefaults.framing == nil)
            #expect(whole.width == 4608 && whole.height == 3456)
        }
    }

    @Test func cameraInsetKeepsTheSensorBorderForDemosaic() throws {
        var sensor = OscuruSensor()
        sensor.width = 128
        sensor.height = 96
        sensor.orientation = 6
        sensor.white = 4095
        sensor.cfa = (0, 1, 1, 2)
        sensor.whiteBalance = (2, 1, 1.5)
        sensor.xyzToCamera = (1, 0, 0, 0, 1, 0, 0, 0, 1)
        sensor.cropX = 3
        sensor.cropY = 5
        sensor.cropWidth = 120
        sensor.cropHeight = 86
        let negative = try CameraFile.describe(sensor)
        let layout = try RawDeveloper.layout(negative)
        #expect(negative.activeArea.width == 128 && negative.activeArea.height == 96)
        #expect(layout.crop.x == 3 && layout.crop.y == 5)
        #expect(layout.facts.width == 86 && layout.facts.height == 120)
        for invalid: Int32 in [-1, 10, .max] {
            sensor.cropX = invalid
            let full = try RawDeveloper.layout(CameraFile.describe(sensor))
            #expect(full.facts.width == 96 && full.facts.height == 128)
        }
    }

    /// Identical sites and calibration, one set unpacked from a DNG and one supplied by
    /// a camera codec. Both must enter the same developer, including after memory pressure.
    @Test func cameraSitesAndDNGUseOneDeveloper() throws {
        var dng = Self.bayer(width: 128, height: 96, noise: 0.02)
        dng.orientation = 6
        let sites = dng.samples
        let negative = try RawNegative(
            bayerWidth: dng.width, height: dng.height, orientation: 6, pattern: dng.cfa.map(Int.init),
            black: Array(repeating: Double(dng.black), count: 4), white: Double(dng.white),
            gains: dng.asShotNeutral.map { 1 / $0 }, xyzToCamera: dng.colorMatrix)
        let file = try RawFile(negative: negative, sites: sites) { sites }
        let source = try RawSource(file: file)
        let expected = try RawSource(data: dng.data())
        #expect(source.width == dng.height && source.height == dng.width)
        let settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let region = PixelRect(x: 0, y: 0, width: source.width, height: source.height)
        let first = try developOnGPU(source, region, k: 1, settings)
        let reference = try developOnGPU(expected, region, k: 1, settings)
        #expect(worst(first, reference, width: region.width).difference < 0.002)
        source.letGo()
        let again = try developOnGPU(source, region, k: 1, settings)
        #expect(again == first)
        let truncated = try RawFile(negative: negative, sites: sites) { [0] }
        truncated.releaseCameraSites()
        #expect(throws: RawNegative.Failure.self) { _ = try truncated.stored() }
    }

    @Test func cameraUnpackerRejectsDNGAndDamagedInput() throws {
        let dng = Self.bayer(width: 64, height: 48).data()
        #expect(throws: RawNegative.Failure.self) { _ = try CameraFile.open(dng) }
        #expect(throws: RawNegative.Failure.self) { _ = try CameraFile.open(Data(repeating: 0, count: 256)) }
        #expect(throws: RawNegative.Failure.self) {
            _ = try RawNegative(bayerWidth: 64, height: 48, orientation: 1, pattern: [0, 1, 1, 2],
                black: [0, 0, 0, 0], white: 4095, gains: [1, 1, 1], xyzToCamera: Array(repeating: 0, count: 9))
        }
    }
}
