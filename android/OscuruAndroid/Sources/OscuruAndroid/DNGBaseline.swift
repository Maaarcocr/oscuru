import Foundation

/// DngCreator's DNGs with more BaselineExposure (as `Dng.kt` writes it on the Kotlin side): the first
/// IFD written again at the end with the tag in it, the header pointed there; every other offset holds.
enum DNGBaseline {
    private static let tag: UInt16 = 50730
    private static let srational: UInt16 = 10

    /// The BaselineExposure in the first IFD, or 0.
    static func value(in dng: Data) -> Double {
        guard let (_, entries, order) = firstIFD(dng) else { return 0 }
        return existing(dng, entries, order)
    }

    /// `dng` with `ev` more BaselineExposure; nil when it isn't a TIFF this can read.
    static func adding(_ ev: Double, to dng: Data) -> Data? {
        guard let (ifd, entries, order) = firstIFD(dng) else { return nil }
        let bytes = [UInt8](dng)
        let total = ev + existing(dng, entries, order)
        let kept = entries.filter { u16(Array($0), 0, order) != tag }
        let next = u32(bytes, ifd + 2 + 12 * entries.count, order)
        var out = bytes
        if out.count % 2 == 1 { out.append(0) }
        let valueAt = out.count
        out += put32(UInt32(bitPattern: Int32((total * 1_000_000).rounded())), order) + put32(1_000_000, order)
        let newIFD = out.count
        let added = put16(tag, order) + put16(srational, order) + put32(1, order) + put32(UInt32(valueAt), order)
        out += put16(UInt16(kept.count + 1), order)
        for entry in (kept.map { Array($0) } + [added]).sorted(by: { u16($0, 0, order) < u16($1, 0, order) }) { out += entry }
        out += put32(next, order)
        out.replaceSubrange(4..<8, with: put32(UInt32(newIFD), order))
        return Data(out)
    }

    private static func firstIFD(_ dng: Data) -> (Int, [Data], Bool)? {
        let bytes = [UInt8](dng.prefix(8))
        guard bytes.count == 8, bytes[0] == bytes[1], bytes[0] == 0x49 || bytes[0] == 0x4D else { return nil }
        let little = bytes[0] == 0x49
        let all = [UInt8](dng)
        let ifd = Int(u32(all, 4, little))
        guard ifd + 2 <= all.count else { return nil }
        let count = Int(u16(all, ifd, little))
        guard ifd + 2 + 12 * count + 4 <= all.count else { return nil }
        let entries = (0..<count).map { Data(all[(ifd + 2 + 12 * $0)..<(ifd + 14 + 12 * $0)]) }
        return (ifd, entries, little)
    }

    private static func existing(_ dng: Data, _ entries: [Data], _ little: Bool) -> Double {
        let all = [UInt8](dng)
        guard let entry = entries.first(where: { u16(Array($0), 0, little) == tag }) else { return 0 }
        let at = Int(u32(Array(entry), 8, little))
        guard at + 8 <= all.count else { return 0 }
        let numerator = Int32(bitPattern: u32(all, at, little)), denominator = Int32(bitPattern: u32(all, at + 4, little))
        return denominator == 0 ? 0 : Double(numerator) / Double(denominator)
    }

    private static func u16(_ b: [UInt8], _ at: Int, _ little: Bool) -> UInt16 {
        little ? UInt16(b[at]) | UInt16(b[at + 1]) << 8 : UInt16(b[at]) << 8 | UInt16(b[at + 1])
    }
    private static func u32(_ b: [UInt8], _ at: Int, _ little: Bool) -> UInt32 {
        let v = (0..<4).map { UInt32(b[at + $0]) }
        return little ? v[0] | v[1] << 8 | v[2] << 16 | v[3] << 24 : v[0] << 24 | v[1] << 16 | v[2] << 8 | v[3]
    }
    private static func put16(_ v: UInt16, _ little: Bool) -> [UInt8] {
        little ? [UInt8(v & 0xff), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xff)]
    }
    private static func put32(_ v: UInt32, _ little: Bool) -> [UInt8] {
        let b = [UInt8(v & 0xff), UInt8(v >> 8 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 24)]
        return little ? b : b.reversed()
    }
}
