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

    /// Lossless JPEG tiles, as cameras write them, are read back as written: a mosaic and a
    /// three-plane picture, with tiles past the picture's edges.
    func testLosslessJPEGTilesAreReadAsWritten() throws {
        for planes in [1, 3] {
            let (w, h) = (100, 70)
            let values = (0..<(w * h * planes)).map { UInt16(($0 * 2_654_435_761) % 4096) }
            var writer = DNGWriter(width: w, height: h)
            writer.planes = planes
            writer.tile = (width: 32, height: 24)
            let file = try RawFile(data: writer.data(samples: values))
            XCTAssertEqual(file.negative.storage.compression, 7)
            XCTAssertEqual(file.negative.storage.offsets.count, 4 * 3)
            XCTAssertEqual(try file.stored().integers, values, "\(planes) planes")
        }
    }

    /// A strip stored block by block (SubTileBlockSize) is read back into rows, at any depth.
    func testSamplesStoredInBlocksAreReadIntoRows() throws {
        let block = (rows: 2, columns: 4)
        for (bits, planes) in [(16, 1), (12, 1), (16, 3)] {
            let values = (0..<(width * height * planes)).map { UInt16(($0 * 2_654_435_761) % (1 << bits)) }
            // The blocks one after another, each row by row.
            var stored: [UInt16] = []
            for top in stride(from: 0, to: height, by: block.rows) {
                for left in stride(from: 0, to: width, by: block.columns) {
                    for y in top..<(top + block.rows) {
                        stored += values[((y * width + left) * planes)..<((y * width + left + block.columns) * planes)]
                    }
                }
            }
            var raw = TestRaw(width: width, height: height, samples: stored, planes: planes, white: (1 << bits) - 1)
            raw.bits = bits
            raw.subTileBlock = block
            let picture = try RawFile(data: raw.data()).stored()
            XCTAssertEqual(picture.integers, values, "\(bits) bits, \(planes) planes")
        }
        // Blocks that don't divide the picture's pieces are refused before decoding.
        var raw = TestRaw(width: width, height: height, samples: samples(4095))
        raw.subTileBlock = (rows: 3, columns: 4)
        XCTAssertThrowsError(try RawFile(data: raw.data()).checkStored())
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
