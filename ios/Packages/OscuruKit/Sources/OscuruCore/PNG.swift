import Foundation

/// Reads a PNG (8 bits a channel, grey or colour, with or without alpha, not interlaced): the
/// pictures and masks the models are scored on. Plain Swift over `Inflate`, so it reads the same on
/// every platform Oscuru's core runs on.
public struct PNGPicture: Equatable, Sendable {
    public let width: Int
    public let height: Int
    /// 1 grey, 2 grey and alpha, 3 RGB, 4 RGBA.
    public let channels: Int
    /// `channels` bytes a pixel, rows from the top.
    public let bytes: [UInt8]

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    public init(data: Data) throws {
        let data = [UInt8](data)
        guard data.count > 8, data[0..<8].elementsEqual([137, 80, 78, 71, 13, 10, 26, 10]) else { throw Failure(description: "not a PNG") }
        var offset = 8
        var header: [UInt8] = []
        var compressed: [UInt8] = []
        while offset + 8 <= data.count {
            let length = data[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            let type = String(decoding: data[offset + 4..<offset + 8], as: UTF8.self)
            let start = offset + 8
            guard start + length + 4 <= data.count else { throw Failure(description: "a chunk runs past the end") }
            switch type {
            case "IHDR": header = Array(data[start..<start + length])
            case "IDAT": compressed += data[start..<start + length]
            default: break
            }
            offset = start + length + 4
            if type == "IEND" { break }
        }
        guard header.count == 13 else { throw Failure(description: "no header") }
        let width = header[0..<4].reduce(0) { $0 << 8 | Int($1) }
        let height = header[4..<8].reduce(0) { $0 << 8 | Int($1) }
        let channels: Int
        switch header[9] {
        case 0: channels = 1
        case 2: channels = 3
        case 4: channels = 2
        case 6: channels = 4
        default: throw Failure(description: "colour type \(header[9]) is not read")
        }
        guard header[8] == 8 else { throw Failure(description: "only 8 bits a channel are read, not \(header[8])") }
        guard header[12] == 0 else { throw Failure(description: "interlaced PNGs are not read") }
        guard width > 0, height > 0 else { throw Failure(description: "empty") }
        let stride = width * channels
        let raw: [UInt8]
        do {
            raw = try Inflate.zlib(compressed, expectedSize: (stride + 1) * height)
        } catch {
            throw Failure(description: "damaged image data")
        }
        guard raw.count >= (stride + 1) * height else { throw Failure(description: "image data too short") }
        var out = [UInt8](repeating: 0, count: stride * height)
        for y in 0..<height {
            let filter = raw[y * (stride + 1)]
            let line = y * (stride + 1) + 1
            let row = y * stride
            for x in 0..<stride {
                let value = Int(raw[line + x])
                let left = x >= channels ? Int(out[row + x - channels]) : 0
                let up = y > 0 ? Int(out[row - stride + x]) : 0
                let upLeft = (x >= channels && y > 0) ? Int(out[row - stride + x - channels]) : 0
                let predicted: Int
                switch filter {
                case 0: predicted = 0
                case 1: predicted = left
                case 2: predicted = up
                case 3: predicted = (left + up) / 2
                case 4:
                    let p = left + up - upLeft
                    let (pa, pb, pc) = (abs(p - left), abs(p - up), abs(p - upLeft))
                    predicted = pa <= pb && pa <= pc ? left : (pb <= pc ? up : upLeft)
                default: throw Failure(description: "filter \(filter) is unknown")
                }
                out[row + x] = UInt8((value + predicted) & 0xFF)
            }
        }
        self.width = width
        self.height = height
        self.channels = channels
        self.bytes = out
    }

    /// As RGB, three bytes a pixel: a grey copied to all three, alpha dropped.
    public var rgb: [UInt8] {
        switch channels {
        case 3: return bytes
        case 1: return bytes.flatMap { [$0, $0, $0] }
        default:
            var out: [UInt8] = []
            out.reserveCapacity(width * height * 3)
            for pixel in 0..<(width * height) {
                let base = pixel * channels
                if channels == 2 {
                    out += [bytes[base], bytes[base], bytes[base]]
                } else {
                    out += [bytes[base], bytes[base + 1], bytes[base + 2]]
                }
            }
            return out
        }
    }

    /// Its first channel as values from 0 to 1: a grey mask.
    public var grey: [Float] {
        (0..<(width * height)).map { Float(bytes[$0 * channels]) / 255 }
    }
}
