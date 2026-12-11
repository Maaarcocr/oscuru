import Foundation
import RawTestFiles
import XCTest

@testable import OscuruCore

/// Reading a raw file's samples as stored: bit depths, and the compressions the platform decodes.
final class RawDecoderTests: XCTestCase {
    private let width = 24, height = 10

    private func samples(_ top: Int) -> [UInt16] {
        (0..<(width * height)).map { (i: Int) -> UInt16 in UInt16((i * 2_654_435_761) % (top + 1)) }
    }

    func testPackedSamplesOfAnyDepthAreReadAsStored() throws {
        for bits in [10, 12, 14, 16] {
            let values = samples((1 << bits) - 1)
            var raw = TestRaw(width: width, height: height, samples: values, white: (1 << bits) - 1)
            raw.bits = bits
            let stored = try RawFile(data: raw.data()).stored()
            XCTAssertFalse(stored.isFloat, "\(bits) bits")
            XCTAssertEqual(stored.integers, values, "\(bits) bits")
        }
        // Wider than 16 bits: kept as floats, at their stored values.
        let values = samples(65535)
        var raw = TestRaw(width: width, height: height, samples: values, white: (1 << 20) - 1)
        raw.bits = 20
        let stored = try RawFile(data: raw.data()).stored()
        XCTAssertTrue(stored.isFloat)
        XCTAssertEqual(stored.floats, values.map(Float.init))
    }

    func testTilesThePlatformDecodesAreReadAsStored() throws {
        let values = samples(4095)
        let plain = TestRaw(width: width, height: height, samples: values)
        // The tests' platform: the strip holds little-endian words.
        let (w, h) = (width, height)
        let decoder: @Sendable (Data) throws -> RawCodecs.Tile = { data in
            var words: [Float] = []
            for i in 0..<(w * h) {
                let low = UInt16(data[data.startIndex + 2 * i]), high = UInt16(data[data.startIndex + 2 * i + 1])
                words.append(Float(low | high << 8))
            }
            return RawCodecs.Tile(width: w, height: h, planes: 1, samples: words)
        }
        for compression in [52546, 34892] {
            var raw = plain
            raw.compression = compression
            let file = try RawFile(data: raw.data())
            // Without the platform's decoder it can't be read, and that is known before decoding.
            XCTAssertThrowsError(try file.checkStored(), "\(compression)")
            let codecs = compression == 52546 ? RawCodecs(jpegXL: decoder) : RawCodecs(lossyJPEG: decoder)
            XCTAssertNoThrow(try file.checkStored(codecs: codecs))
            let stored = try file.stored(codecs: codecs)
            // Whole numbers stay whole numbers.
            XCTAssertFalse(stored.isFloat, "\(compression)")
            XCTAssertEqual(stored.integers, values, "\(compression)")
        }
    }

    func testACompressionItDoesNotReadIsKnownBeforeDecoding() throws {
        var raw = TestRaw(width: width, height: height, samples: samples(4095))
        raw.compression = 65000
        let file = try RawFile(data: raw.data())
        XCTAssertThrowsError(try file.checkStored())
        XCTAssertThrowsError(try file.stored())
        raw.compression = 1
        raw.bits = 33
        XCTAssertThrowsError(try RawFile(data: raw.data()).checkStored())
    }
}
