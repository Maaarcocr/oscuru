// Decoding and applying Camera Raw's profile tables follows the DNG SDK 1.7.1
// (dng_big_table.cpp, dng_reference.cpp):
// Copyright 2006-2023 Adobe Systems Incorporated. All Rights Reserved.
// This product includes DNG technology under license by Adobe Systems Incorporated.

import Foundation

/// A creative profile that came with a Lightroom preset: the tables its author made, read from the
/// preset file the person opened, applied as Camera Raw applies them (after the base rendering, on
/// linear ProPhoto RGB), at the preset's amount.
///
/// The tables are large, so the state and the look keep only the profile's name, amount and the
/// id of its tables, which `ProfileLibrary` keeps (as the preset stored them: Adobe's text encoding
/// of compressed binary, whose format is published in the DNG SDK) and decodes when the photo is
/// rendered. Oscuru ships no tables: a profile it has none for is only named, for the assistant,
/// except Lightroom's black and white profiles, which Oscuru renders by name from its own fitted
/// model (`FittedModel.monochrome`), with no tables.
public struct CreativeProfile: Codable, Equatable, Sendable {
    public var name: String
    /// 0 to the table's own maximum (usually 2); 1 is the profile as made.
    public var amount: Double
    /// The tables' id in `ProfileLibrary`; nil for a profile rendered by name (`isFittedMonochrome`).
    public var tables: String?
    /// The profile's own develop settings (Camera Raw keeps them in the look, beside its tables), at
    /// amount 1: added to the photo's, times `amount`, when it is rendered (`RenderPlan`).
    public var settings: [String: Double]

    public init(name: String, amount: Double = 1, tables: String?, settings: [String: Double] = [:]) {
        self.name = name
        self.amount = amount
        self.tables = tables
        self.settings = settings
    }

    public var json: JSONValue {
        var members: [String: JSONValue] = ["name": .string(name), "amount": .number(amount)]
        if let tables { members["tables"] = .string(tables) }
        if !settings.isEmpty { members["settings"] = .object(settings.mapValues { .number($0) }) }
        return .object(members)
    }

    /// The settings it renders with: its own, or for a fitted black and white profile named without
    /// them (Lightroom stores its presets' looks "stubbed", without parameters) the fitted model's.
    public var effectiveSettings: [String: Double] {
        guard settings.isEmpty, tables == nil, isFittedMonochrome else { return settings }
        let mono = FittedModelParameters.fitted.monochrome
        return mono.looks[name]?.settings ?? mono.settings
    }

    /// The names a profile's own settings may have: the photo's numeric settings.
    static func allowsSetting(_ name: String) -> Bool { DevelopSpecs.global.contains { $0.name == name } }

    /// One of Lightroom's black and white profiles that Oscuru's fitted model renders by name.
    public var isFittedMonochrome: Bool { CreativeProfile.isFittedMonochrome(name) }

    public static func isFittedMonochrome(_ name: String) -> Bool {
        name == "Adobe Monochrome" || FittedModelParameters.fitted.monochrome.looks[name] != nil
            || ["B&W Orange Filter v2", "B&W Red Filter v2", "B&W Yellow Filter v2"].contains(name)
    }

    /// Reads one from a state or look, checking it.
    public static func parse(_ path: String, _ value: JSONValue) throws -> CreativeProfile {
        let members = try checkKeys(path, value, ["name", "amount", "tables", "settings"])
        guard let name = members["name"]?.stringValue, !name.isEmpty else { throw StateError("\(path).name must be a non-empty string") }
        let tables = members["tables"]?.stringValue
        if let tables, tables.isEmpty { throw StateError("\(path).tables must be a non-empty string") }
        if tables == nil, !isFittedMonochrome(name) { throw StateError("\(path).tables is needed for \(name)") }
        let amount = try members["amount"].map { try checkNumber("\(path).amount", $0, (0, 2)) } ?? 1
        var settings: [String: Double] = [:]
        if let value = members["settings"], value != .null {
            guard let object = value.objectValue else { throw StateError("\(path).settings must be an object of numbers") }
            for (key, number) in object {
                guard allowsSetting(key), let spec = DevelopSpecs.spec(named: key) else { throw StateError("\(path).settings has no setting \(key)") }
                let range = spec.max - spec.min
                settings[key] = try checkNumber("\(path).settings.\(key)", number, (-range, range))
            }
        }
        return CreativeProfile(name: name, amount: amount, tables: tables, settings: settings)
    }

    /// True when its tables are at hand and decode.
    public var isUsable: Bool { transform != nil }

    /// What it does to a colour in linear ProPhoto RGB (D50), or nil when its tables are missing or
    /// do not decode.
    public var transform: (@Sendable (inout Double, inout Double, inout Double) -> Void)? {
        guard let tables, let stored = ProfileLibrary.shared.tables(tables) else { return nil }
        let look = stored.lookTable.flatMap(ProfileTables.lookTable)
        let rgb = stored.rgbTable.flatMap(ProfileTables.rgbTable)
        if look == nil && rgb == nil { return nil }
        let amount = amount
        return { r, g, b in
            look?.apply(&r, &g, &b, amount: amount)
            rgb?.apply(&r, &g, &b, amount: amount)
        }
    }
}

/// The tables of the creative profiles the person has brought in, by id: in memory, and in a
/// folder the app gives it (`folder`), one file per profile, so they outlive the app.
public final class ProfileLibrary: @unchecked Sendable {
    public static let shared = ProfileLibrary()

    public struct Tables: Codable, Equatable, Sendable {
        public var rgbTable: String?
        public var lookTable: String?
    }

    private let lock = NSLock()
    private var known: [String: Tables] = [:]
    /// Where tables are kept; nil keeps them in memory only.
    public var folder: URL? {
        get { lock.withLock { storedFolder } }
        set { lock.withLock { storedFolder = newValue } }
    }
    private var storedFolder: URL?

    public init() {}

    /// Keeps a profile's tables and returns their id, the same for the same tables.
    @discardableResult
    public func add(rgbTable: String?, lookTable: String?) -> String {
        let tables = Tables(rgbTable: rgbTable, lookTable: lookTable)
        let id = ProfileLibrary.id(of: (rgbTable ?? "") + "|" + (lookTable ?? ""))
        lock.lock()
        known[id] = tables
        let folder = storedFolder
        lock.unlock()
        if let folder, let data = try? JSONEncoder().encode(tables) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: folder.appendingPathComponent("\(id).json"), options: .atomic)
        }
        return id
    }

    public func tables(_ id: String) -> Tables? {
        lock.lock()
        if let hit = known[id] {
            lock.unlock()
            return hit
        }
        let folder = storedFolder
        lock.unlock()
        guard id.allSatisfy({ $0.isHexDigit }), let folder, let data = try? Data(contentsOf: folder.appendingPathComponent("\(id).json")),
            let tables = try? JSONDecoder().decode(Tables.self, from: data)
        else { return nil }
        lock.withLock { known[id] = tables }
        return tables
    }

    /// FNV-1a, 64 bits, as hex: stable across launches and platforms.
    static func id(of text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

/// Camera Raw's profile tables: decoding them from XMP text, and applying them.
public enum ProfileTables {
    /// Text to bytes: like Z85, with Adobe's own character set.
    static func binary(fromText text: String) -> [UInt8] {
        // Index by character code minus 32; 0xFF marks characters that are not part of the encoding.
        let table: [UInt8] = [
            0xFF, 0x44, 0xFF, 0x54, 0x53, 0x52, 0xFF, 0x49, 0x4B, 0x4C, 0x46, 0x41, 0xFF, 0x3F, 0x3E, 0x45,
            0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x40, 0xFF, 0xFF, 0x42, 0xFF, 0x47,
            0x51, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32,
            0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x4D, 0xFF, 0x4E, 0x43, 0xFF,
            0x48, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18,
            0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x4F, 0x4A, 0x50, 0xFF, 0xFF,
        ]
        var out: [UInt8] = []
        out.reserveCapacity(text.utf8.count / 5 * 4 + 4)
        var phase = 0
        var value: UInt32 = 0
        let powers: [UInt32] = [1, 85, 85 * 85, 85 * 85 * 85, 85 * 85 * 85 * 85]
        for byte in text.utf8 {
            guard byte >= 32, byte <= 127 else { continue }
            let digit = table[Int(byte) - 32]
            guard digit <= 85 else { continue }
            if phase == 0 { value = 0 }
            value = value &+ UInt32(digit) &* powers[phase]
            phase += 1
            if phase == 5 {
                out += [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 24)]
                phase = 0
            }
        }
        // A short last group: its bytes, as the DNG SDK writes them out.
        if phase > 1 {
            var tail = [UInt8](repeating: 0, count: phase - 1)
            for index in 0..<(phase - 1) { tail[index] = UInt8(value >> UInt32(8 * index) & 0xFF) }
            out += tail
        }
        return out
    }

    /// The table's binary form: four bytes of uncompressed size, then a zlib stream.
    static func uncompressed(_ text: String) -> [UInt8]? {
        let bytes = binary(fromText: text)
        guard bytes.count > 6 else { return nil }
        let size = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
        guard size > 0, size < 64 << 20, let data = try? Inflate.zlib(Array(bytes[4...]), expectedSize: size), data.count == size else { return nil }
        return data
    }

    /// Little-endian reads.
    struct Stream {
        let bytes: [UInt8]
        var position = 0

        var remaining: Int { bytes.count - position }

        mutating func uint32() throws -> UInt32 {
            guard remaining >= 4 else { throw Inflate.Failure() }
            defer { position += 4 }
            return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[position + $1]) << UInt32(8 * $1) }
        }

        mutating func uint16() throws -> UInt16 {
            guard remaining >= 2 else { throw Inflate.Failure() }
            defer { position += 2 }
            return UInt16(bytes[position]) | UInt16(bytes[position + 1]) << 8
        }

        mutating func float32() throws -> Double { Double(Float(bitPattern: try uint32())) }

        mutating func float64() throws -> Double {
            let low = UInt64(try uint32())
            let high = UInt64(try uint32())
            return Double(bitPattern: high << 32 | low)
        }
    }

    // MARK: RGB tables

    public struct RGBTable: Sendable {
        public var dimensions: Int
        public var divisions: Int
        /// RGB triples, 0 to 1: `divisions` of them (1D) or `divisions`³, red slowest, blue fastest (3D).
        public var samples: [Float]
        public var primaries: Int
        public var gamma: Int
        public var extendsGamut: Bool
        public var minAmount: Double
        public var maxAmount: Double

        func apply(_ r: inout Double, _ g: inout Double, _ b: inout Double, amount requested: Double) {
            let amount = min(maxAmount, max(minAmount, requested))
            let toTable = ProfileTables.fromProPhoto(primaries)
            let inTable = ProfileTables.times(toTable, [r, g, b])
            var (x, y, z) = (inTable[0], inTable[1], inTable[2])
            let deltas = (x - ColorPipeline.clamp01(x), y - ColorPipeline.clamp01(y), z - ColorPipeline.clamp01(z))
            x = ProfileTables.encode(ColorPipeline.clamp01(x), gamma)
            y = ProfileTables.encode(ColorPipeline.clamp01(y), gamma)
            z = ProfileTables.encode(ColorPipeline.clamp01(z), gamma)
            var (tx, ty, tz) = dimensions == 1 ? lookup1D(x, y, z) : lookup3D(x, y, z)
            if amount != 1 {
                tx = ColorPipeline.clamp01(x + amount * (tx - x))
                ty = ColorPipeline.clamp01(y + amount * (ty - y))
                tz = ColorPipeline.clamp01(z + amount * (tz - z))
            }
            x = ProfileTables.decode(tx, gamma)
            y = ProfileTables.decode(ty, gamma)
            z = ProfileTables.decode(tz, gamma)
            if extendsGamut {
                x += deltas.0
                y += deltas.1
                z += deltas.2
            }
            let back = ProfileTables.times(ProfileTables.toProPhoto(primaries), [x, y, z])
            (r, g, b) = (back[0], back[1], back[2])
        }

        func lookup1D(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
            func channel(_ value: Double, _ offset: Int) -> Double {
                let scaled = value * Double(divisions - 1)
                let index = min(Int(scaled), divisions - 2)
                let fraction = scaled - Double(index)
                return Double(samples[index * 3 + offset]) * (1 - fraction) + Double(samples[(index + 1) * 3 + offset]) * fraction
            }
            return (channel(r, 0), channel(g, 1), channel(b, 2))
        }

        /// Tetrahedral interpolation, as the DNG SDK does it.
        func lookup3D(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
            let n = divisions
            let scale = Double(n - 1)
            let (rs, gs, bs) = (r * scale, g * scale, b * scale)
            let (ri, gi, bi) = (min(Int(rs), n - 2), min(Int(gs), n - 2), min(Int(bs), n - 2))
            let (rf, gf, bf) = (rs - Double(ri), gs - Double(gi), bs - Double(bi))
            let o001 = 1
            let o010 = n
            let o100 = n * n
            let (offset1, offset2, f1, f2, f3): (Int, Int, Double, Double, Double)
            if gf >= rf {
                if bf >= gf {
                    (offset1, offset2, f1, f2, f3) = (o001, o010 + o001, bf, gf, rf)
                } else if bf >= rf {
                    (offset1, offset2, f1, f2, f3) = (o010, o010 + o001, gf, bf, rf)
                } else {
                    (offset1, offset2, f1, f2, f3) = (o010, o100 + o010, gf, rf, bf)
                }
            } else {
                if bf >= rf {
                    (offset1, offset2, f1, f2, f3) = (o001, o100 + o001, bf, rf, gf)
                } else if bf >= gf {
                    (offset1, offset2, f1, f2, f3) = (o100, o100 + o001, rf, bf, gf)
                } else {
                    (offset1, offset2, f1, f2, f3) = (o100, o100 + o010, rf, gf, bf)
                }
            }
            let base = ri * o100 + gi * o010 + bi
            let o111 = o100 + o010 + o001
            let (w0, w1, w2) = (1 - f1, f1 - f2, f2 - f3)
            func channel(_ c: Int) -> Double {
                w0 * Double(samples[base * 3 + c]) + w1 * Double(samples[(base + offset1) * 3 + c]) + w2 * Double(samples[(base + offset2) * 3 + c])
                    + f3 * Double(samples[(base + o111) * 3 + c])
            }
            return (channel(0), channel(1), channel(2))
        }
    }

    public static func rgbTable(_ text: String) -> RGBTable? {
        cached(text) { bytes in
            var stream = Stream(bytes: bytes)
            guard try stream.uint32() == 1, try stream.uint32() == 1 else { return nil }
            let dimensions = Int(try stream.uint32())
            let divisions = Int(try stream.uint32())
            guard (dimensions == 1 && (2...4096).contains(divisions)) || (dimensions == 3 && (2...32).contains(divisions)) else { return nil }
            func nop(_ index: Int) -> Int { (index * 0xFFFF + divisions / 2) / (divisions - 1) }
            var samples: [Float] = []
            if dimensions == 1 {
                for index in 0..<divisions {
                    for _ in 0..<3 { samples.append(Float(UInt16(truncatingIfNeeded: Int(try stream.uint16()) + nop(index))) / 65535) }
                }
            } else {
                samples.reserveCapacity(divisions * divisions * divisions * 3)
                for r in 0..<divisions {
                    for g in 0..<divisions {
                        for b in 0..<divisions {
                            for index in [r, g, b] { samples.append(Float(UInt16(truncatingIfNeeded: Int(try stream.uint16()) + nop(index))) / 65535) }
                        }
                    }
                }
            }
            let primaries = Int(try stream.uint32())
            let gamma = Int(try stream.uint32())
            let gamut = Int(try stream.uint32())
            guard primaries < 5, gamma < 5, gamut < 2 else { return nil }
            let minAmount = try stream.float64()
            let maxAmount = try stream.float64()
            guard (0...1).contains(minAmount), maxAmount >= 1 else { return nil }
            return RGBTable(
                dimensions: dimensions, divisions: divisions, samples: samples, primaries: primaries, gamma: gamma, extendsGamut: gamut == 1, minAmount: minAmount,
                maxAmount: maxAmount)
        }
    }

    // MARK: Hue, saturation and value tables

    public struct LookTable: Sendable {
        public var hues: Int
        public var saturations: Int
        public var values: Int
        /// Hue shift (degrees), saturation scale, value scale: value slowest, then hue, saturation fastest.
        public var deltas: [Float]
        /// True when the value dimension is indexed by sRGB-encoded value.
        public var sRGBValues: Bool
        public var minAmount: Double
        public var maxAmount: Double

        func apply(_ r: inout Double, _ g: inout Double, _ b: inout Double, amount requested: Double) {
            let amount = min(maxAmount, max(minAmount, requested))
            var (h, s, v) = ProfileTables.hsv(max(0, r), max(0, g), max(0, b))
            let hScale = hues < 2 ? 0 : Double(hues) / 6
            let sScale = Double(saturations - 1)
            let hueStep = saturations
            let valStep = hues * hueStep
            let hScaled = h * hScale
            let sScaled = s * sScale
            var h0 = Int(hScaled)
            let s0 = min(Int(sScaled), saturations - 2)
            var h1 = h0 + 1
            if h0 >= hues - 1 {
                h0 = hues - 1
                h1 = 0
            }
            let hf = hScaled - Double(h0)
            let sf = sScaled - Double(s0)
            var vEncoded = v
            var v0 = 0
            var vf = 0.0
            if values > 1 {
                if sRGBValues { vEncoded = ColorPipeline.encode(ColorPipeline.clamp01(v)) }
                let vScaled = vEncoded * Double(values - 1)
                v0 = min(Int(vScaled), values - 2)
                vf = vScaled - Double(v0)
            }
            func entry(_ value: Int, _ hue: Int, _ sat: Int, _ part: Int) -> Double { Double(deltas[(value * valStep + hue * hueStep + sat) * 3 + part]) }
            func blend(_ part: Int) -> Double {
                func atSat(_ sat: Int) -> Double {
                    let low = (1 - hf) * entry(v0, h0, sat, part) + hf * entry(v0, h1, sat, part)
                    guard values > 1 else { return low }
                    let high = (1 - hf) * entry(v0 + 1, h0, sat, part) + hf * entry(v0 + 1, h1, sat, part)
                    return (1 - vf) * low + vf * high
                }
                return (1 - sf) * atSat(s0) + sf * atSat(min(s0 + 1, saturations - 1))
            }
            let hueShift = blend(0) * amount
            let satScale = 1 + (blend(1) - 1) * amount
            let valScale = 1 + (blend(2) - 1) * amount
            h += hueShift * 6 / 360
            s = min(s * satScale, 1)
            vEncoded = ColorPipeline.clamp01(vEncoded * valScale)
            v = values > 1 && sRGBValues ? ColorPipeline.decode(vEncoded) : vEncoded
            (r, g, b) = ProfileTables.rgb(h, s, v)
        }
    }

    public static func lookTable(_ text: String) -> LookTable? {
        cached(text) { bytes in
            var stream = Stream(bytes: bytes)
            guard try stream.uint32() == 0 else { return nil }
            let version = try stream.uint32()
            guard version == 1 || version == 2 else { return nil }
            let hues = Int(try stream.uint32())
            let saturations = Int(try stream.uint32())
            let values = Int(try stream.uint32())
            guard (1...360).contains(hues), (2...100).contains(saturations), (1...256).contains(values), hues * saturations * values <= 360 * 100 * 4 * 16 else {
                return nil
            }
            var deltas: [Float] = []
            deltas.reserveCapacity(hues * saturations * values * 3)
            for _ in 0..<(hues * saturations * values * 3) { deltas.append(Float(try stream.float32())) }
            let encoding = try stream.uint32()
            guard encoding < 2 else { return nil }
            var minAmount = 1.0
            var maxAmount = 1.0
            if version == 2 {
                minAmount = try stream.float64()
                maxAmount = try stream.float64()
                guard (0...1).contains(minAmount), maxAmount >= 1 else { return nil }
            }
            return LookTable(
                hues: hues, saturations: saturations, values: values, deltas: deltas, sRGBValues: encoding == 1, minAmount: minAmount, maxAmount: maxAmount)
        }
    }

    // MARK: Colour

    /// HSV with hue 0 to 6, as the DNG SDK has it.
    static func hsv(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let v = max(r, g, b)
        let gap = v - min(r, g, b)
        guard gap > 0 else { return (0, 0, v) }
        var h: Double
        if r == v {
            h = (g - b) / gap
            if h < 0 { h += 6 }
        } else if g == v {
            h = 2 + (b - r) / gap
        } else {
            h = 4 + (r - g) / gap
        }
        return (h, gap / v, v)
    }

    static func rgb(_ hue: Double, _ s: Double, _ v: Double) -> (Double, Double, Double) {
        guard s > 0, hue.isFinite else { return (v, v, v) }
        var h = hue.truncatingRemainder(dividingBy: 6)
        if h < 0 { h += 6 }
        let i = Int(h)
        let f = h - Double(i)
        let p = v * (1 - s)
        let q = v * (1 - s * f)
        let t = v * (1 - s * (1 - f))
        switch i {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }

    /// The tables' gamma encodings: linear, sRGB, 1.8, 2.2, Rec. 2020.
    static func encode(_ x: Double, _ gamma: Int) -> Double {
        switch gamma {
        case 1: return ColorPipeline.encode(x)
        case 2: return pow(x, 1 / 1.8)
        case 3: return pow(x, 1 / 2.2)
        case 4: return x < 0.018053968510807 ? x * 4.5 : 1.09929682680944 * pow(x, 0.45) - 0.09929682680944
        default: return x
        }
    }

    static func decode(_ y: Double, _ gamma: Int) -> Double {
        switch gamma {
        case 1: return ColorPipeline.decode(y)
        case 2: return pow(y, 1.8)
        case 3: return pow(y, 2.2)
        case 4: return y < 0.081242858298635 ? y / 4.5 : pow((y + 0.09929682680944) / 1.09929682680944, 1 / 0.45)
        default: return y
        }
    }

    /// Linear RGB of the tables' primaries (sRGB, Adobe RGB, ProPhoto, Display P3, Rec. 2020) from
    /// linear ProPhoto, through XYZ with D65 adapted to D50 (Bradford), and back.
    static func fromProPhoto(_ primaries: Int) -> [Double] { conversions[min(primaries, 4)].0 }
    static func toProPhoto(_ primaries: Int) -> [Double] { conversions[min(primaries, 4)].1 }

    static let conversions: [([Double], [Double])] = {
        let d50 = [0.3457, 0.3585]
        let d65 = [0.3127, 0.3290]
        let proPhoto = rgbToXYZ([[0.7347, 0.2653], [0.1596, 0.8404], [0.0366, 0.0001]], white: d50)
        let bradford = adaptation(from: d65, to: d50)
        func d65Space(_ chroma: [[Double]]) -> [Double] { multiply(bradford, rgbToXYZ(chroma, white: d65)) }
        let spaces = [
            d65Space([[0.64, 0.33], [0.30, 0.60], [0.15, 0.06]]),
            d65Space([[0.64, 0.33], [0.21, 0.71], [0.15, 0.06]]),
            proPhoto,
            d65Space([[0.680, 0.320], [0.265, 0.690], [0.150, 0.060]]),
            d65Space([[0.708, 0.292], [0.170, 0.797], [0.131, 0.046]]),
        ]
        return spaces.map { space in (multiply(invert(space), proPhoto), multiply(invert(proPhoto), space)) }
    }()

    static func xyz(_ xy: [Double]) -> [Double] { [xy[0] / xy[1], 1, (1 - xy[0] - xy[1]) / xy[1]] }

    static func rgbToXYZ(_ chroma: [[Double]], white: [Double]) -> [Double] {
        let columns = chroma.map(xyz)
        let m = [columns[0][0], columns[1][0], columns[2][0], columns[0][1], columns[1][1], columns[2][1], columns[0][2], columns[1][2], columns[2][2]]
        let w = xyz(white)
        let inverse = invert(m)
        let s = times(inverse, w)
        return (0..<9).map { m[$0] * s[$0 % 3] }
    }

    static func adaptation(from source: [Double], to target: [Double]) -> [Double] {
        let cone = [0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296]
        let (s, t) = (xyz(source), xyz(target))
        let cs = times(cone, s)
        let ct = times(cone, t)
        let scale: [Double] = [ct[0] / cs[0], 0, 0, 0, ct[1] / cs[1], 0, 0, 0, ct[2] / cs[2]]
        return multiply(invert(cone), multiply(scale, cone))
    }

    /// A 3×3 matrix (row by row) times a vector.
    static func times(_ m: [Double], _ v: [Double]) -> [Double] {
        var out = [0.0, 0.0, 0.0]
        for row in 0..<3 {
            var sum = 0.0
            for column in 0..<3 { sum += m[row * 3 + column] * v[column] }
            out[row] = sum
        }
        return out
    }

    static func multiply(_ a: [Double], _ b: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: 9)
        for row in 0..<3 {
            for column in 0..<3 {
                var sum = 0.0
                for k in 0..<3 { sum += a[row * 3 + k] * b[k * 3 + column] }
                out[row * 3 + column] = sum
            }
        }
        return out
    }

    static func invert(_ m: [Double]) -> [Double] {
        // Cofactors, transposed, over the determinant.
        func minor(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> Double { m[a] * m[d] - m[b] * m[c] }
        let c00 = minor(4, 5, 7, 8)
        let c01 = minor(2, 1, 8, 7)
        let c02 = minor(1, 2, 4, 5)
        let c10 = minor(5, 3, 8, 6)
        let c11 = minor(0, 2, 6, 8)
        let c12 = minor(2, 0, 5, 3)
        let c20 = minor(3, 4, 6, 7)
        let c21 = minor(1, 0, 7, 6)
        let c22 = minor(0, 1, 3, 4)
        let det = m[0] * c00 + m[1] * c10 + m[2] * c20
        return [c00, c01, c02, c10, c11, c12, c20, c21, c22].map { $0 / det }
    }

    // MARK: Cache

    private static let lock = NSLock()
    nonisolated(unsafe) private static var decoded: [String: Any] = [:]

    /// Decodes a table once per text: photos re-render often and the text does not change.
    static func cached<T>(_ text: String, _ make: ([UInt8]) throws -> T?) -> T? {
        lock.lock()
        if let hit = decoded[text] as? T {
            lock.unlock()
            return hit
        }
        lock.unlock()
        guard let bytes = uncompressed(text), let made = try? make(bytes) else { return nil }
        lock.lock()
        if decoded.count > 16 { decoded.removeAll() }
        decoded[text] = made
        lock.unlock()
        return made
    }
}
