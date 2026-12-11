import Foundation

/// The lossless JPEG of DNG raw data (ITU T.81, process 14): each sample is written as its
/// difference from a prediction made from its neighbours, in a Huffman code.
enum LosslessJPEG {
    /// The samples of one picture, row after row, each row's components side by side.
    /// `quirk16`: DNG files before 1.1 store a 16-bit difference of −32768 with 16 more bits,
    /// as Adobe's early encoder did (DNG 1.7.1, appendix A, compatibility issue 2).
    static func decode(_ input: UnsafeBufferPointer<UInt8>, quirk16: Bool = false) throws -> [UInt16] {
        func byte(_ position: Int) throws -> Int {
            guard position >= 0, position < input.count else { throw DNG.Failure.damaged("a compressed piece ends early") }
            return Int(input[position])
        }
        func word(_ position: Int) throws -> Int { try byte(position) << 8 | byte(position + 1) }
        guard try word(0) == 0xFFD8 else { throw DNG.Failure.damaged("a compressed piece is not a JPEG") }
        var at = 2

        var tables = [[UInt16]](repeating: [], count: 4)
        var precision = 0
        var rows = 0
        var columns = 0
        var components: [Int] = []
        var tableOf: [Int: Int] = [:]
        var restartInterval = 0
        var predictor = 1
        var transform = 0
        var scan = false
        while !scan {
            guard try byte(at) == 0xFF else { throw DNG.Failure.damaged("a compressed piece has no marker where one belongs") }
            let marker = try byte(at + 1)
            if marker == 0xFF {
                at += 1
                continue
            }
            let length = try word(at + 2)
            let body = at + 4
            switch marker {
            case 0xC4:
                var position = body
                while position < at + 2 + length {
                    let slot = try byte(position) & 0x0F
                    guard slot < 4 else { throw DNG.Failure.damaged("a compressed piece names a code table that cannot be") }
                    var lengths: [Int] = []
                    for index in 0..<16 { lengths.append(try byte(position + 1 + index)) }
                    position += 17
                    // Every 16-bit run of input, to the length of the code it starts with and that code's symbol.
                    var table = [UInt16](repeating: 0, count: 65536)
                    var code = 0
                    for bits in 1...16 {
                        for _ in 0..<lengths[bits - 1] {
                            let symbol = try byte(position)
                            position += 1
                            guard code < (1 << bits) else { throw DNG.Failure.damaged("a compressed piece has a code table that cannot be") }
                            let first = code << (16 - bits)
                            let entry = UInt16(bits << 8 | symbol)
                            for index in first..<(first + (1 << (16 - bits))) { table[index] = entry }
                            code += 1
                        }
                        code <<= 1
                    }
                    tables[slot] = table
                }
            case 0xC3:
                precision = try byte(body)
                rows = try word(body + 1)
                columns = try word(body + 3)
                let count = try byte(body + 5)
                components = try (0..<count).map { try byte(body + 6 + $0 * 3) }
            case 0xDD:
                restartInterval = try word(body)
            case 0xDA:
                let count = try byte(body)
                for index in 0..<count { tableOf[try byte(body + 1 + index * 2)] = try byte(body + 2 + index * 2) >> 4 }
                predictor = try byte(body + 1 + count * 2)
                transform = try byte(body + 3 + count * 2) & 0x0F
                scan = true
            case 0xC0, 0xC1, 0xC2:
                throw DNG.Failure.unsupported("a piece of its raw picture is not lossless JPEG")
            default:
                break
            }
            at += 2 + length
        }
        guard precision >= 2, precision <= 16, rows > 0, columns > 0, !components.isEmpty, components.count <= 4, (1...7).contains(predictor), transform < precision else {
            throw DNG.Failure.damaged("a compressed piece does not describe a picture")
        }
        // Every component's code table, one after another.
        let planes = components.count
        var codes = [UInt16](repeating: 0, count: planes * 65536)
        for (plane, component) in components.enumerated() {
            guard let slot = tableOf[component], slot < 4, !tables[slot].isEmpty else { throw DNG.Failure.damaged("a compressed piece lacks a code table") }
            codes.replaceSubrange((plane * 65536)..<((plane + 1) * 65536), with: tables[slot])
        }

        let rowLength = columns * planes
        var output = [UInt16](repeating: 0, count: rowLength * rows)
        var bits = Bits(input: input.baseAddress!, count: input.count, position: at)
        let start = 1 << (precision - transform - 1)
        var sinceRestart = 0
        var restartRow = 0
        var broken = false
        codes.withUnsafeBufferPointer { codes in
            output.withUnsafeMutableBufferPointer { out in
                let codes = codes.baseAddress!
                let out = out.baseAddress!
                for row in 0..<rows {
                    for column in 0..<columns {
                        if restartInterval > 0, sinceRestart == restartInterval {
                            // A restart: the bits start again at a byte, after a marker, and prediction starts afresh.
                            bits.restart()
                            sinceRestart = 0
                            restartRow = row
                        }
                        sinceRestart += 1
                        let fresh = restartInterval > 0 && sinceRestart == 1
                        for plane in 0..<planes {
                            let index = row * rowLength + column * planes + plane
                            let predicted: Int
                            if fresh || (row == restartRow && column == 0) {
                                predicted = start
                            } else if row == restartRow {
                                predicted = Int(out[index - planes])
                            } else if column == 0 {
                                predicted = Int(out[index - rowLength])
                            } else if predictor == 1 {
                                predicted = Int(out[index - planes])
                            } else {
                                let left = Int(out[index - planes])
                                let above = Int(out[index - rowLength])
                                let corner = Int(out[index - rowLength - planes])
                                switch predictor {
                                case 2: predicted = above
                                case 3: predicted = corner
                                case 4: predicted = left + above - corner
                                case 5: predicted = left + ((above - corner) >> 1)
                                case 6: predicted = above + ((left - corner) >> 1)
                                default: predicted = (left + above) >> 1
                                }
                            }
                            bits.fill()
                            let entry = codes[plane << 16 | Int(bits.buffer >> 48)]
                            let length = Int(entry >> 8)
                            let size = Int(entry & 0xFF)
                            if length == 0 || size > 16 { broken = true }
                            bits.buffer <<= UInt64(length)
                            bits.held -= length
                            var difference = 0
                            if size == 16 && !quirk16 {
                                difference = 32768
                            } else if size > 0 {
                                // At least 41 bits are still held, more than any size.
                                let value = Int(bits.buffer >> UInt64(64 - size))
                                bits.buffer <<= UInt64(size)
                                bits.held -= size
                                difference = value < (1 << (size - 1)) ? value - (1 << size) + 1 : value
                            }
                            out[index] = UInt16(truncatingIfNeeded: predicted + difference)
                        }
                    }
                    if broken { break }
                }
                if transform > 0 { for index in 0..<(rowLength * rows) { out[index] <<= UInt16(transform) } }
            }
        }
        if broken { throw DNG.Failure.damaged("a compressed piece has bits that are no code") }
        return output
    }

    // MARK: Writing

    /// `samples` (`rows` rows of `columns` pixels, `components` side by side, each below
    /// 2^`precision`) as lossless JPEG with `predictor`, each component's differences in a Huffman
    /// code made for them (ITU T.81, annex K.2), as cameras write DNG tiles: a Bayer tile is two
    /// components side by side, in half as many columns.
    static func encode(_ samples: [UInt16], columns: Int, rows: Int, components: Int, precision: Int = 16, predictor: Int = 1) -> [UInt8] {
        precondition(samples.count >= columns * rows * components && (1...4).contains(components) && (2...16).contains(precision) && (1...7).contains(predictor))
        let rowLength = columns * components
        // Each sample's difference from its prediction (made as `decode` makes it), modulo 2^16,
        // as −32767…32768.
        var differences = [Int32](repeating: 0, count: rowLength * rows)
        var counts = [[Int]](repeating: [Int](repeating: 0, count: 17), count: components)
        let start = 1 << (precision - 1)
        for row in 0..<rows {
            for column in 0..<columns {
                for plane in 0..<components {
                    let index = row * rowLength + column * components + plane
                    let predicted: Int
                    if row == 0 && column == 0 {
                        predicted = start
                    } else if row == 0 {
                        predicted = Int(samples[index - components])
                    } else if column == 0 {
                        predicted = Int(samples[index - rowLength])
                    } else {
                        let left = Int(samples[index - components])
                        let above = Int(samples[index - rowLength])
                        let corner = Int(samples[index - rowLength - components])
                        switch predictor {
                        case 1: predicted = left
                        case 2: predicted = above
                        case 3: predicted = corner
                        case 4: predicted = left + above - corner
                        case 5: predicted = left + ((above - corner) >> 1)
                        case 6: predicted = above + ((left - corner) >> 1)
                        default: predicted = (left + above) >> 1
                        }
                    }
                    var difference = (Int(samples[index]) - predicted) & 0xFFFF
                    if difference > 32768 { difference -= 65536 }
                    differences[index] = Int32(difference)
                    counts[plane][size(difference)] += 1
                }
            }
        }

        var out: [UInt8] = [0xFF, 0xD8]
        func word(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
        // A code table for each component, in the slot of its number.
        var codes: [[(code: Int, length: Int)]] = []
        for plane in 0..<components {
            let table = LosslessJPEG.table(counts[plane])
            out += [0xFF, 0xC4]
            out += word(2 + 1 + 16 + table.symbols.count)
            out.append(UInt8(plane))
            out += table.lengths
            out += table.symbols
            var codeOf = [(code: Int, length: Int)](repeating: (0, 0), count: 17)
            var code = 0, k = 0
            for length in 1...16 {
                for _ in 0..<Int(table.lengths[length - 1]) {
                    codeOf[Int(table.symbols[k])] = (code, length)
                    code += 1
                    k += 1
                }
                code <<= 1
            }
            codes.append(codeOf)
        }
        out += [0xFF, 0xC3]
        out += word(8 + 3 * components)
        out.append(UInt8(precision))
        out += word(rows)
        out += word(columns)
        out.append(UInt8(components))
        for plane in 0..<components { out += [UInt8(plane), 0x11, 0] }
        out += [0xFF, 0xDA]
        out += word(6 + 2 * components)
        out.append(UInt8(components))
        for plane in 0..<components { out += [UInt8(plane), UInt8(plane << 4)] }
        out += [UInt8(predictor), 0, 0]

        out.reserveCapacity(out.count + differences.count * 2)
        var buffer: UInt64 = 0
        var held = 0
        func put(_ value: Int, _ bits: Int) {
            buffer = buffer << UInt64(bits) | UInt64(value & ((1 << bits) - 1))
            held += bits
            while held >= 8 {
                let byte = UInt8(buffer >> UInt64(held - 8) & 0xFF)
                out.append(byte)
                // A data byte of FF is followed by a zero, so that it is no marker.
                if byte == 0xFF { out.append(0) }
                held -= 8
            }
        }
        for (index, difference) in differences.enumerated() {
            let d = Int(difference), s = size(d)
            let code = codes[index % components][s]
            put(code.code, code.length)
            if s > 0, s < 16 { put(d < 0 ? d + (1 << s) - 1 : d, s) }
        }
        // The last byte filled with ones.
        if held > 0 { put(0x7F, 8 - held) }
        return out + [0xFF, 0xD9]
    }

    /// How many bits a difference takes: its Huffman symbol (16 for 32768, which takes no more).
    @inline(__always)
    private static func size(_ difference: Int) -> Int {
        difference == 0 ? 0 : difference == 32768 ? 16 : Int.bitWidth - abs(difference).leadingZeroBitCount
    }

    /// A Huffman code for symbols 0…16 used `counts` times, as a DHT gives it: how many codes have
    /// each length from 1 to 16, and the symbols, shortest code first. ITU T.81, annex K.2: the
    /// Huffman procedure with a symbol kept back so that no code is all ones, its lengths over 16
    /// brought down, the symbols sorted by length.
    static func table(_ counts: [Int]) -> (lengths: [UInt8], symbols: [UInt8]) {
        let kept = counts.count
        var frequency = counts + [1]
        var codeSize = [Int](repeating: 0, count: kept + 1)
        var others = [Int](repeating: -1, count: kept + 1)
        while true {
            // The two least frequent (the larger symbol first among equals), merged.
            var v1 = -1, v2 = -1
            for v in 0...kept where frequency[v] > 0 && (v1 < 0 || frequency[v] <= frequency[v1]) { v1 = v }
            for v in 0...kept where frequency[v] > 0 && v != v1 && (v2 < 0 || frequency[v] <= frequency[v2]) { v2 = v }
            guard v1 >= 0, v2 >= 0 else { break }
            frequency[v1] += frequency[v2]
            frequency[v2] = 0
            var v = v1
            codeSize[v] += 1
            while others[v] >= 0 {
                v = others[v]
                codeSize[v] += 1
            }
            others[v] = v2
            v = v2
            codeSize[v] += 1
            while others[v] >= 0 {
                v = others[v]
                codeSize[v] += 1
            }
        }
        var bits = [Int](repeating: 0, count: 2 * kept + 2)
        for v in 0...kept where codeSize[v] > 0 { bits[codeSize[v]] += 1 }
        // Lengths over 16: two codes of the longest length become one a bit shorter, and a
        // shorter code becomes two a bit longer (figure K.3).
        for i in stride(from: bits.count - 1, to: 16, by: -1) {
            while bits[i] > 0 {
                var j = i - 2
                while bits[j] == 0 { j -= 1 }
                bits[i] -= 2
                bits[i - 1] += 1
                bits[j + 1] += 2
                bits[j] -= 1
            }
        }
        // The kept-back symbol had the longest code.
        var longest = 16
        while bits[longest] == 0 { longest -= 1 }
        bits[longest] -= 1
        var symbols: [UInt8] = []
        for length in 1..<bits.count {
            for v in 0..<kept where codeSize[v] == length { symbols.append(UInt8(v)) }
        }
        return (bits[1...16].map { UInt8($0) }, symbols)
    }

    /// A JPEG's entropy-coded bits, most significant first, with its stuffed zero bytes taken out.
    private struct Bits {
        let input: UnsafePointer<UInt8>
        let count: Int
        var position: Int
        var buffer: UInt64 = 0
        var held = 0

        /// Tops the buffer up to more than 56 bits; past the data's end, with zeros.
        @inline(__always)
        mutating func fill() {
            while held <= 56 {
                var next: UInt64 = 0
                if position < count {
                    let value = input[position]
                    if value != 0xFF {
                        next = UInt64(value)
                        position += 1
                    } else if position + 1 < count, input[position + 1] == 0 {
                        // FF 00 is a data byte of FF; FF and anything else is a marker, where the data ends.
                        next = 0xFF
                        position += 2
                    }
                }
                buffer |= next << UInt64(56 - held)
                held += 8
            }
        }

        /// Goes on after the next restart marker, at a whole byte.
        mutating func restart() {
            held = 0
            buffer = 0
            // The buffer may have read ahead to the marker, never past it.
            while position + 1 < count, !(input[position] == 0xFF && (0xD0...0xD7).contains(input[position + 1])) { position += 1 }
            position += 2
        }
    }
}
