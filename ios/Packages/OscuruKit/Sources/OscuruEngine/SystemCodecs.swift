import CoreGraphics
import Foundation
import ImageIO
import OscuruCore

extension RawCodecs {
    /// Apple's decoders for the compressed raw tiles the core's reader leaves to the platform: JPEG XL
    /// (DNG 1.7, as ProRAW uses) and lossy JPEG. Samples come back as stored, the way the DNG SDK
    /// reads them: whole numbers at the decoded type's full range (0…255 or 0…65535), floats as they
    /// are, and no colour management.
    static let system = RawCodecs(jpegXL: { try SystemCodecs.tile($0) }, lossyJPEG: { try SystemCodecs.tile($0) })
}

enum SystemCodecs {
    static func tile(_ data: Data) throws -> RawCodecs.Tile {
        let failed = EngineError.cannotOpen("a compressed tile of its raw picture can't be decoded")
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw failed }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        // Floats only where the tile holds floats: a whole-number tile decoded as floats would come
        // back scaled to 0…1.
        let isFloat = (properties?[kCGImagePropertyIsFloat] as? Bool) ?? false
        let options = [kCGImageSourceShouldCache: false, kCGImageSourceShouldAllowFloat: isFloat] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options), let bytes = image.dataProvider?.data as Data? else { throw failed }

        let width = image.width, height = image.height, bytesPerRow = image.bytesPerRow
        let bits = image.bitsPerComponent
        guard width > 0, height > 0, [8, 16, 32].contains(bits), image.bitsPerPixel % bits == 0 else { throw failed }
        let components = image.bitsPerPixel / bits
        let alpha = image.alphaInfo
        let alphaFirst = [CGImageAlphaInfo.first, .premultipliedFirst, .noneSkipFirst].contains(alpha)
        let planes = alpha == .none || alpha == .alphaOnly ? components : components - 1
        guard planes >= 1, bytes.count >= bytesPerRow * (height - 1) + width * image.bitsPerPixel / 8 else { throw failed }
        let info = image.bitmapInfo
        let floats = info.contains(.floatComponents)
        let order = CGImageByteOrderInfo(rawValue: info.rawValue & CGBitmapInfo.byteOrderMask.rawValue)
        let little = order == .order16Little || order == .order32Little
        // Eight-bit components packed little-endian in 32-bit pixels sit in memory back to front.
        let reversed = bits == 8 && order == .order32Little && image.bitsPerPixel == 32
        let skip = planes < components && alphaFirst ? 1 : 0

        var samples = [Float](repeating: 0, count: width * height * planes)
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for y in 0..<height {
                let row = y * bytesPerRow
                for x in 0..<width {
                    for p in 0..<planes {
                        var component = p + skip
                        if reversed { component = components - 1 - component }
                        let at = row + (x * components + component) * bits / 8
                        let value: Float
                        switch (bits, floats) {
                        case (8, _):
                            value = Float(raw[at])
                        case (16, false):
                            let word = raw.loadUnaligned(fromByteOffset: at, as: UInt16.self)
                            value = Float(little ? UInt16(littleEndian: word) : UInt16(bigEndian: word))
                        case (16, true):
                            let word = raw.loadUnaligned(fromByteOffset: at, as: UInt16.self)
                            value = Float(Float16(bitPattern: little ? UInt16(littleEndian: word) : UInt16(bigEndian: word)))
                        case (32, true):
                            let word = raw.loadUnaligned(fromByteOffset: at, as: UInt32.self)
                            value = Float(bitPattern: little ? UInt32(littleEndian: word) : UInt32(bigEndian: word))
                        default:
                            let word = raw.loadUnaligned(fromByteOffset: at, as: UInt32.self)
                            value = Float(little ? UInt32(littleEndian: word) : UInt32(bigEndian: word))
                        }
                        samples[(y * width + x) * planes + p] = value
                    }
                }
            }
        }
        return RawCodecs.Tile(width: width, height: height, planes: planes, samples: samples)
    }
}
