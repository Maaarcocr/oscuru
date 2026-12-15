import CUnpack
import Foundation
import RawTestFiles
import Testing

@testable import OscuruCore
@testable import OscuruGPU
@testable import OscuruRaw

extension RawSourceTests {
    // Entirely synthetic, including the RAF container. Big-endian sensor ramp
    // and tile directory, little-endian TIFF fields, no preview or real photo.
    private func testRAF() -> Data {
        var data = Data(repeating: 0, count: 1536)
        func put(_ at: Int, _ bytes: [UInt8]) {
            data.replaceSubrange(at..<(at + bytes.count), with: bytes)
        }
        func be(_ v: Int) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 255)] }
        func le(_ v: Int) -> [UInt8] { withUnsafeBytes(of: Int32(v).littleEndian) { Array($0) } }
        put(0, Array("FUJIFILMCCD-RAW ".utf8))
        put(28, Array("X-T2".utf8))
        for (i, v) in [128, 100, 256, 1280 + 144 * 96 * 2].enumerated() {
            put(92 + i * 4, [0, 0] + be(v))
        }
        put(128, [0, 0, 0, 5])
        var pos = 132
        func field(_ tag: Int, _ value: [UInt8]) {
            put(pos, be(tag) + be(value.count) + value)
            pos += 4 + value.count
        }
        field(0x100, be(96) + be(144))
        field(0x110, be(6) + be(6))
        field(0x111, be(80) + be(128))
        field(0x130, [0, 8, 0, 0])
        field(0x131, withUnsafeBytes(of: xTransSensor().xtrans) { Array($0.reversed()) })
        put(256, [73, 73, 42, 0, 8, 0, 0, 0])
        let tags = [(271, 2, 9, 256), (274, 3, 1, 6), (0xf001, 4, 1, 144), (0xf002, 4, 1, 96),
                    (0xf003, 4, 1, 14), (0xf006, 4, 1, 0), (0xf007, 4, 1, 1280),
                    (0xf008, 4, 1, 144 * 96 * 2), (0xf00a, 4, 36, 320), (0xf00b, 10, 23, 512),
                    (0xf00e, 4, 3, 272), (0xf010, 10, 23, 768)]
        put(264, [UInt8(tags.count), 0])
        for (i, tag) in tags.enumerated() {
            let code = Array(be(tag.0).reversed()) + [UInt8(tag.1), 0]
            put(266 + 12 * i, code + le(tag.2) + le(tag.3))
        }
        put(512, Array("FUJIFILM".utf8))
        put(528, le(302) + le(604) + le(453))
        for i in 0..<36 { put(576 + 4 * i, le(1024)) }
        for start in [768, 1024] {
            put(start, le(75) + le(11))
            for i in 0...10 {
                put(start + (1 + i) * 8, le(i) + le(10))
                let value = start == 768 ? -5 * i * i : 10000 - 20 * i * i
                put(start + (12 + i) * 8, le(value) + le(100))
            }
        }
        for i in 0..<(144 * 96) { data.append(contentsOf: be(i)) }
        return data
    }

    @Test func syntheticRAFUsesNativeCodesProfileAndOptics() throws {
        let data = testRAF()
        let file = try CameraFile.open(data)
        let n = file.negative
        #expect(n.isXTrans && n.planes == 3 && n.orientation == 6)
        #expect(n.width == 128 && n.height == 80)
        #expect(n.black.levels == [1024, 1024, 1024])
        #expect(n.baselineExposure == 0.15)
        #expect(CameraResponse.Capture(n)?.name == "Fujifilm X-T2")
        #expect(n.opcodes3.map(\.id) == [3, 1])
        let rgb = try file.stored().integers
        #expect(rgb[1] == 870 && rgb[6] == 872 && rgb[17] == 875)
        let source = try RawSource(data: data)
        #expect(source.width == 80 && source.height == 128 && source.facts.lens != nil)
        let region = PixelRect(x: 0, y: 0, width: 80, height: 128)
        let settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let a = try developOnGPU(source, region, k: 1, settings)
        let b = try RawDeveloper(file: file).develop(settings, k: 1).pixels
        #expect(worst(a, b, floor: 0.1, width: 80).difference < 0.003)
    }

    @Test func rafRejectsInvalidSignaturePhaseAndNonUniformBlack() throws {
        for (index, value) in [(12, 0), (168, 0), (576, 128)] {
            var data = testRAF()
            data[index] = UInt8(value)
            #expect(throws: RawNegative.Failure.self) { _ = try CameraFile.open(data) }
        }
        var invalid = testRAF()
        invalid.replaceSubrange(772..<776, with: [0, 0, 0, 0])
        let badLens = try CameraFile.open(invalid)
        #expect(badLens.negative.opcodes3.map(\.id) == [3])
    }

    @Test func rafMetadataIsIsolatedFromBayerAndLinearDNGs() throws {
        var bayer = cameraSensor(make: "Fujifilm", model: "X-T2")
        bayer.fujiDynamicRange = 400
        bayer.white = 16383
        bayer.black = (1024, 1024, 1024, 1024)
        let n = try CameraFile.describe(bayer)
        #expect(!n.isXTrans && n.cfa?.isBayer == true && n.baselineExposure == 0)
        #expect(CameraFile.expansion(bayer) == nil)
        let light = Self.scene(width: 64, height: 48)
        let samples = TestRaw.planes(width: 64, height: 48, light: light)
        let data = TestRaw(width: 64, height: 48, samples: samples, planes: 3, white: 65535).data()
        #expect(throws: RawNegative.Failure.self) { _ = try CameraFile.open(data) }
        let linear = try RawFile(data: data)
        #expect(!linear.negative.isMosaic && !linear.negative.isXTrans)
        let stored = try linear.stored()
        #expect(stored.integers == samples)
    }


    private func xTransSensor(phase: Int = 0) -> OscuruSensor {
        var sensor = cameraSensor(make: "Fujifilm", model: "X-S10")
        sensor.isXTrans = true
        sensor.width = 37
        sensor.height = 41
        let tile = [1,1,0,1,1,2, 1,1,2,1,1,0, 2,0,1,0,2,1,
                    1,1,2,1,1,0, 1,1,0,1,1,2, 0,2,1,2,0,1]
        withUnsafeMutableBytes(of: &sensor.xtrans) { pattern in
            for i in 0..<36 {
                let x = (i + phase) % 6
                let y = (i / 6 + phase / 6) % 6
                pattern[i] = UInt8(tile[6 * y + x])
            }
        }
        return sensor
    }

    @Test func xTransKeepsEveryMeasuredCodeAndEveryFlatEdge() {
        for phase in 0..<36 {
            var sensor = xTransSensor(phase: phase)
            let colors = withUnsafeBytes(of: sensor.xtrans) { Array($0) }
            let width = Int(sensor.width), count = width * Int(sensor.height)
            let channels = (0..<count).map { i in Int(colors[6 * (i / width % 6) + (i % width) % 6]) }
            let flat: [UInt16] = [64, 1300, 5500]
            var samples = channels.map { flat[$0] }
            var rgb = [UInt16](repeating: 0, count: count * 3)
            #expect(oscuru_demosaic_xtrans(&sensor, samples, count, &rgb, count * 3))
            #expect(rgb.indices.allSatisfy { rgb[$0] == flat[$0 % 3] })
            samples = (0..<count).map { UInt16(truncatingIfNeeded: $0 * 107) }
            #expect(oscuru_demosaic_xtrans(&sensor, samples, count, &rgb, count * 3))
            #expect(samples.indices.allSatisfy { rgb[3 * $0 + channels[$0]] == samples[$0] })
        }
    }

    @Test func xTransRejectsUnknownTilesAndTruncatedBuffers() {
        var sensor = xTransSensor()
        let n = Int(sensor.width * sensor.height)
        let samples = [UInt16](repeating: 128, count: n)
        var rgb = [UInt16](repeating: 0, count: 3 * n)
        #expect(!oscuru_demosaic_xtrans(&sensor, samples, n - 1, &rgb, 3 * n))
        #expect(!oscuru_demosaic_xtrans(&sensor, samples, n, &rgb, 3 * n - 1))
        sensor.xtrans.0 = 0
        #expect(!oscuru_demosaic_xtrans(&sensor, samples, n, &rgb, 3 * n))
    }

    @Test func xTransRestoresCaptureHeadroomAndReopensAfterEviction() throws {
        var sensor = xTransSensor()
        for (range, stops) in [(100, 0), (200, 1), (400, 2), (65535, 0)] {
            sensor.fujiDynamicRange = UInt16(range)
            let n = try CameraFile.describe(sensor)
            #expect(n.isMosaic && n.cfa == nil && n.planes == 3)
            #expect(n.baselineExposure == Double(stops))
        }
        sensor.orientation = 6
        let n = try CameraFile.describe(sensor)
        let samples = [UInt16](repeating: 1200, count: n.width * n.height)
        let file = try RawFile(negative: n, sites: samples, expand: CameraFile.expansion(sensor)) { samples }
        let source = try RawSource(file: file)
        #expect(source.width == n.height && source.height == n.width)
        let region = PixelRect(x: 0, y: 0, width: source.width, height: source.height)
        let settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let first = try developOnGPU(source, region, k: 1, settings)
        source.letGo()
        let again = try developOnGPU(source, region, k: 1, settings)
        #expect(first == again)
    }


    @Test func lossyNEFUsesInclusiveKnotSpacingAndPreservesTheClippingBoundary() {
        for count in [4096, 16384] {
            let top = count / 4
            var curve = (0..<count).map { UInt16(3 * min($0, top)) }
            oscuru_nikon_curve(&curve, count)
            let expected = (0..<count).map { i in
                let x = Double(min(i, top)) * 255 / Double(count - 1)
                return UInt16((x * Double(3 * (count / 256))).rounded())
            }
            #expect(curve == expected)
            #expect(curve[top] > curve[top - 1])
            #expect(curve[top] == curve.last)
        }
    }

    @Test func lossyNEFCanEndWithAFullScaleSentinel() {
        for count in [4096, 16384] {
            let step = count / 256, end = 255 * step, top = count / 4
            let level = count - 4
            // Same useful knots. One table repeats the plateau, the other
            // interpolates from it to full scale in the padding interval.
            var flat = (0..<count).map { UInt16(min($0, top) * level / top) }
            var ramp = flat
            for j in 1..<step { ramp[end + j] += UInt16(3 * j / step) }
            let original = ramp
            oscuru_nikon_curve(&flat, count)
            oscuru_nikon_curve(&ramp, count)
            #expect(ramp[top] < level)
            #expect(ramp[...end] == flat[...end])
            #expect(ramp[(end + 1)...] == original[(end + 1)...])

            var damaged = original
            damaged[end + 2] += 1
            let before = damaged
            oscuru_nikon_curve(&damaged, count)
            #expect(damaged == before)
        }
    }

    @Test func unfamiliarNEFCurvesAreLeftAlone() {
        let identity = (0..<4096).map { UInt16($0) }
        let clipped = identity.map { min($0, 1024) }
        var damaged = clipped
        damaged[508] = 0
        for input in [identity, Array(clipped.prefix(2048)), damaged, identity.map({ min($0, 1023) })] {
            var curve = input
            let count = curve.count
            oscuru_nikon_curve(&curve, count)
            #expect(curve == input)
        }
    }

    private func cameraSensor(make: String = "", model: String = "") -> OscuruSensor {
        var sensor = OscuruSensor()
        withUnsafeMutableBytes(of: &sensor.make) { $0.copyBytes(from: make.utf8) }
        withUnsafeMutableBytes(of: &sensor.model) { $0.copyBytes(from: model.utf8) }
        sensor.width = 128
        sensor.height = 96
        sensor.white = 4095
        sensor.black = (128, 128, 128, 128)
        sensor.cfa = (0, 1, 1, 2)
        sensor.whiteBalance = (2, 1, 1.5)
        sensor.xyzToCamera = (1, 0, 0, 0, 1, 0, 0, 0, 1)
        sensor.orientation = 1
        sensor.iso = 400
        sensor.seconds = 1.0 / 125
        return sensor
    }

    @Test func lx7RepairsOnlyIsolatedZeroCodesBeforeSubtractingBlack() {
        var sensor = cameraSensor(make: "Panasonic", model: "DMC-LX7")
        sensor.width = 16
        sensor.height = 16
        sensor.cfa = (1, 0, 2, 1)
        sensor.black = (142, 142, 142, 142)
        var samples = [UInt16](repeating: 151, count: 256)
        var expected = samples
        for (x, y) in [(4, 4), (11, 5), (11, 10), (4, 11)] {
            let i = y * 16 + x
            let offsets = x % 2 == y % 2 ? [-17, -15, 15, 17] : [-32, -2, 2, 32]
            for (offset, value) in zip(offsets, [103, 207, 220, 316]) {
                samples[i + offset] = UInt16(value)
                expected[i + offset] = UInt16(value)
            }
            samples[i] = 0
            expected[i] = 212 // 211.5 rounds up.
        }
        // A border site and adjacent missing sites in the same colour plane stay untouched.
        for i in [3, 7 * 16 + 6, 7 * 16 + 8] { samples[i] = 0; expected[i] = 0 }
        let count = samples.count
        var check = samples
        var other = cameraSensor(make: "Nikon", model: "D3200")
        other.width = 16
        other.height = 16
        oscuru_repair_lx7(&other, &check, count)
        oscuru_repair_lx7(&sensor, &check, count - 1)
        #expect(check == samples)
        oscuru_repair_lx7(&sensor, &samples, count)
        #expect(samples == expected)
    }

    @Test func cameraKeepsEquivalentFocalLengthSeparateFromLensMillimetres() throws {
        var sensor = cameraSensor()
        sensor.focalLength = 70
        let untagged = try CameraFile.describe(sensor)
        #expect(untagged.capture.focalLength35mm == nil)
        sensor.focalLength35mm = 105
        let tagged = try CameraFile.describe(sensor)
        #expect(tagged.capture.focalLength == 70)
        #expect(tagged.capture.focalLength35mm == 105)
    }

    @Test func standardCanonHighlightPriorityRestoresOneStopOnly() throws {
        var sensor = cameraSensor()
        for mode: Int32 in [0, 1, 2, -1, .max] {
            sensor.canonHighlightTonePriority = mode
            let negative = try CameraFile.describe(sensor)
            let facts = try RawDeveloper.layout(negative).facts
            #expect(facts.baselineExposure == (mode == 1 ? 1 : 0))
            #expect(negative.capture.iso == 400)
            #expect(negative.capture.exposureTime == sensor.seconds)
        }
    }

    @Test func sonyReferenceWhiteIsIndependentOfTheCodeCeiling() throws {
        for (model, maximum, reference) in [
            ("ILCE-7M3", 16383, 16300), ("ILCE-7M3", 16380, 16300),
            ("ZV-E10", 16383, 16383), ("ZV-E10", 16380, 16380),
        ] {
            var sensor = cameraSensor(make: "Sony", model: model)
            sensor.white = UInt32(maximum)
            sensor.black = (512, 512, 512, 512)
            let n = try CameraFile.describe(sensor)
            #expect(n.whiteLevels == [Double(reference)])
            #expect(n.baselineExposure == 0.35)
            let facts = try RawDeveloper.layout(n).facts
            #expect(facts.baselineExposure == 0.35)
            #expect(facts.measuredCapture != nil)
            sensor.black.0 = 0
            let unknown = try CameraFile.describe(sensor)
            #expect(unknown.whiteLevels == [Double(maximum)])
            #expect(unknown.baselineExposure == 0)
        }
    }

    @Test func adjacentPedestalsSelectDistinctSensorModes() throws {
        var sensor = cameraSensor(make: "Panasonic", model: "DMC-LX7")
        for (low, high, white): (UInt32, UInt32, Double) in [(142, 142, 3971), (143, 143, 3956), (144, 145, 3956)] {
            sensor.black = (low, high, high, low)
            let n = try CameraFile.describe(sensor)
            #expect(n.whiteLevels == [white])
            #expect(n.black.levels == [low, high, high, low].map(Double.init))
            #expect(n.baselineExposure == -0.25)
        }
        sensor.black = (142, 143, 143, 142)
        let other = try CameraFile.describe(sensor)
        #expect(other.whiteLevels == [4095])
        #expect(other.baselineExposure == 0)
    }

    @Test func extendedSensitivityAndHeadroomFollowTheReadout() throws {
        var nikon = cameraSensor(make: "Nikon", model: "D800")
        nikon.black = (0, 0, 0, 0)
        for (maximum, white): (UInt32, Double) in [(4095, 3880), (16383, 15520)] {
            nikon.white = maximum
            for iso in [50.0, 400] {
                nikon.iso = iso
                let n = try CameraFile.describe(nikon)
                #expect(n.whiteLevels == [white])
                #expect(n.baselineExposure == (iso == 50 ? -0.65 : 0.35))
            }
        }
        nikon.iso = 50
        nikon.black = (400, 400, 400, 400)
        #expect(try CameraFile.describe(nikon).baselineExposure == 0)
        var canon = cameraSensor(make: "Canon", model: "EOS R8")
        canon.white = 16383
        canon.black = (511, 511, 512, 512)
        canon.canonHighlightTonePriority = 1
        let r8 = try CameraFile.describe(canon)
        #expect(r8.whiteLevels == [16384])
        #expect(r8.baselineExposure == 1.27)
        canon.black = (2048, 2048, 2048, 2048)
        let other = try CameraFile.describe(canon)
        #expect(other.whiteLevels == [16383])
        #expect(other.baselineExposure == 1)
    }

    @Test func nativeCalibrationPreservesSiteBlacksAndAddsCaptureHeadroomOnce() throws {
        var sensor = cameraSensor(make: "Canon", model: "EOS 700D")
        sensor.white = 15360
        sensor.black = (2047, 2047, 2048, 2047)
        for mode: Int32 in [0, 1, 2] {
            sensor.canonHighlightTonePriority = mode
            let negative = try CameraFile.describe(sensor)
            #expect(negative.whiteLevels == [12277])
            #expect(negative.black.levels == [2047, 2047, 2048, 2047])
            let facts = try RawDeveloper.layout(negative).facts
            #expect(abs(facts.baselineExposure - (mode == 1 ? 0.91 : -0.09)) < 1e-12)
        }
    }

    @Test func nativeCalibrationRequiresTheCameraAndItsReadoutMode() throws {
        var sensor = cameraSensor(make: "Nikon", model: "D5600")
        for (maximum, black, white): (UInt32, UInt32, Double) in [(4095, 150, 3972), (16383, 600, 15892)] {
            sensor.white = maximum
            sensor.black = (black, black, black, black)
            let negative = try CameraFile.describe(sensor)
            #expect(negative.whiteLevels == [white])
            #expect(negative.baselineExposure == 0.2)
        }

        var wrongMake = cameraSensor(make: "Other", model: "D5600")
        wrongMake.white = sensor.white
        wrongMake.black = sensor.black
        var wrongMaximum = sensor
        wrongMaximum.white = 16000
        var wrongPedestal = sensor
        wrongPedestal.black.2 = 150
        for unknown in [wrongMake, wrongMaximum, wrongPedestal] {
            let negative = try CameraFile.describe(unknown)
            #expect(negative.whiteLevels == [Double(unknown.white)])
            #expect(negative.baselineExposure == 0)
        }
    }

    @Test func missingNEFInsetUsesTheFullSizePreviewDimensionsInSensorCoordinates() throws {
        var sensor = OscuruSensor()
        sensor.white = 4095
        sensor.cfa = (0, 1, 1, 2)
        sensor.whiteBalance = (2, 1, 1.5)
        sensor.xyzToCamera = (1, 0, 0, 0, 1, 0, 0, 0, 1)
        sensor.width = 3899
        sensor.height = 2616
        sensor.leftMargin = 2
        sensor.nikonPreviewWidth = 3872
        sensor.nikonPreviewHeight = 2592
        sensor.orientation = 1
        let negative = try CameraFile.describe(sensor)
        let layout = try RawDeveloper.layout(negative)
        #expect(negative.activeArea.width == 3899 && negative.activeArea.height == 2616)
        #expect(layout.crop.x == 14 && layout.crop.y == 12)
        #expect(layout.facts.width == 3872 && layout.facts.height == 2592)

        sensor.width = 4948
        sensor.height = 3280
        sensor.leftMargin = 0
        sensor.nikonPreviewWidth = 4928
        sensor.nikonPreviewHeight = 3264
        sensor.orientation = 8
        let turned = try RawDeveloper.layout(CameraFile.describe(sensor))
        #expect(turned.crop.x == 8 && turned.crop.y == 8)
        #expect(turned.facts.width == 3264 && turned.facts.height == 4928)

        // An explicit crop always wins, even if the embedded preview is a different size.
        sensor.cropX = 1
        sensor.cropY = 3
        sensor.cropWidth = 4940
        sensor.cropHeight = 3272
        let tagged = try RawDeveloper.layout(CameraFile.describe(sensor))
        #expect(tagged.crop.x == 1 && tagged.crop.y == 3)
        #expect(tagged.facts.width == 3272 && tagged.facts.height == 4940)
    }

    @Test func thumbnailOrIncompleteNEFMetadataCannotTrimTheRaw() throws {
        var sensor = OscuruSensor()
        sensor.width = 4948
        sensor.height = 3280
        sensor.white = 4095
        sensor.cfa = (0, 1, 1, 2)
        sensor.whiteBalance = (2, 1, 1.5)
        sensor.xyzToCamera = (1, 0, 0, 0, 1, 0, 0, 0, 1)
        sensor.orientation = 1
        for (w, h) in [(0, 0), (160, 120), (4096, 3264), (4928, 3200), (4928, 3288), (4927, 3264), (3264, 4928)] {
            sensor.nikonPreviewWidth = UInt16(w)
            sensor.nikonPreviewHeight = UInt16(h)
            let layout = try RawDeveloper.layout(CameraFile.describe(sensor))
            #expect(layout.facts.width == 4948 && layout.facts.height == 3280)
        }
        sensor.nikonPreviewWidth = 4928
        sensor.nikonPreviewHeight = 3264
        sensor.frameWidth = 4000
        sensor.frameHeight = 3000
        let framed = try RawDeveloper.layout(CameraFile.describe(sensor))
        #expect(framed.facts.width == 4948 && framed.facts.height == 3280)
        #expect(framed.facts.photoDefaults.framing != nil)
    }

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
            sensorWidth: dng.width, height: dng.height, orientation: 6, bayer: dng.cfa.map(Int.init),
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
            _ = try RawNegative(sensorWidth: 64, height: 48, orientation: 1, bayer: [0, 1, 1, 2],
                black: [0, 0, 0, 0], white: 4095, gains: [1, 1, 1], xyzToCamera: Array(repeating: 0, count: 9))
        }
    }
}
