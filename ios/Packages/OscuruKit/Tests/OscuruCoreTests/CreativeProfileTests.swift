import XCTest

@testable import OscuruCore

final class CreativeProfileTests: XCTestCase {
    // MARK: Building tables as Camera Raw stores them

    /// Bytes as zlib with stored (uncompressed) blocks.
    static func zlibStored(_ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x78, 0x01]
        var index = 0
        repeat {
            let chunk = Array(data[index..<min(data.count, index + 65535)])
            index += chunk.count
            out.append(index >= data.count ? 1 : 0)
            let length = UInt16(chunk.count)
            out += [UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8(~length >> 8)]
            out += chunk
        } while index < data.count
        return out + [0, 0, 0, 0]
    }

    /// Adobe's text encoding of a table's binary form (size, then zlib).
    static func text(_ binary: [UInt8]) -> String {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?`'|()[]{}@%$#")
        let size = UInt32(binary.count)
        let bytes = [UInt8(size & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size >> 16 & 0xFF), UInt8(size >> 24)] + zlibStored(binary)
        var out = ""
        var index = 0
        while index < bytes.count {
            let group = Array(bytes[index..<min(bytes.count, index + 4)])
            var value: UInt32 = 0
            for (offset, byte) in group.enumerated() { value |= UInt32(byte) << UInt32(8 * offset) }
            let digits = group.count + 1
            var rest = value
            for _ in 0..<digits {
                out.append(alphabet[Int(rest % 85)])
                rest /= 85
            }
            index += 4
        }
        return out
    }

    static func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(value >> UInt32(8 * $0) & 0xFF) } }
    static func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }
    static func le64(_ value: Double) -> [UInt8] { (0..<8).map { UInt8(value.bitPattern >> UInt64(8 * $0) & 0xFF) } }
    static func f32(_ value: Float) -> [UInt8] { le32(value.bitPattern) }

    /// A 3D RGB table whose entries are `map` of each grid point (0 to 1, in the table's encoding).
    static func rgbTable(divisions n: Int, primaries: UInt32 = 0, gamma: UInt32 = 1, map: (Double, Double, Double) -> (Double, Double, Double)) -> String {
        var bytes = le32(1) + le32(1) + le32(3) + le32(UInt32(n))
        func nop(_ index: Int) -> Int { (index * 0xFFFF + n / 2) / (n - 1) }
        for r in 0..<n {
            for g in 0..<n {
                for b in 0..<n {
                    let (x, y, z) = map(Double(r) / Double(n - 1), Double(g) / Double(n - 1), Double(b) / Double(n - 1))
                    for (value, index) in [(x, r), (y, g), (z, b)] {
                        let target = Int((min(1, max(0, value)) * 65535).rounded())
                        bytes += le16(UInt16(truncatingIfNeeded: target - nop(index)))
                    }
                }
            }
        }
        return text(bytes + le32(primaries) + le32(gamma) + le32(0) + le64(0) + le64(2))
    }

    /// A 2.5D hue, saturation, value table that turns every hue by `shift` degrees.
    static func lookTable(shift: Float, hues: Int = 6, saturations: Int = 3) -> String {
        var bytes = le32(0) + le32(2) + le32(UInt32(hues)) + le32(UInt32(saturations)) + le32(1)
        for _ in 0..<(hues * saturations) { bytes += f32(shift) + f32(1) + f32(1) }
        return text(bytes + le32(0) + le64(0) + le64(2))
    }

    // MARK: Decoding

    func testInflatesDynamicHuffmanBlocks() throws {
        let compressed: [UInt8] = [
            120, 218, 53, 150, 1, 98, 36, 57, 8, 3, 223, 106, 176, 225, 255, 63, 72, 149, 58, 179, 151, 75, 102, 186, 109, 3, 146, 16, 222, 125, 83, 85, 115, 223, 187, 231, 222, 243, 234, 28,
            127, 170, 206, 157, 219, 251, 106, 231, 206, 212, 229, 53, 63, 93, 44, 63, 143, 231, 123, 107, 122, 123, 30, 123, 89, 126, 89, 199, 155, 121, 231, 236, 178, 116, 238, 189, 197, 234, 126, 179,
            28, 211, 135, 147, 251, 240, 195, 65, 44, 156, 126, 203, 25, 123, 118, 250, 251, 248, 120, 249, 238, 214, 157, 239, 47, 43, 107, 139, 77, 110, 35, 141, 215, 137, 226, 57, 117, 201, 150, 231,
            181, 199, 5, 9, 73, 204, 49, 165, 115, 217, 237, 233, 60, 228, 205, 222, 219, 135, 60, 137, 82, 212, 181, 103, 216, 63, 77, 16, 242, 122, 77, 162, 254, 246, 88, 118, 46, 153, 165, 32,
            182, 16, 133, 119, 219, 28, 215, 221, 115, 203, 82, 14, 161, 134, 80, 28, 181, 179, 77, 97, 125, 137, 244, 252, 59, 135, 239, 124, 43, 130, 177, 156, 111, 205, 207, 187, 143, 138, 154, 141,
            22, 67, 18, 224, 70, 29, 67, 230, 195, 147, 97, 61, 229, 12, 103, 215, 237, 242, 76, 234, 161, 90, 32, 226, 96, 150, 147, 51, 208, 128, 55, 75, 220, 93, 124, 152, 240, 195, 254, 35,
            46, 87, 148, 239, 229, 196, 99, 81, 176, 193, 39, 208, 63, 77, 157, 82, 65, 121, 123, 100, 22, 82, 200, 169, 76, 41, 81, 134, 68, 225, 7, 84, 46, 21, 202, 180, 120, 89, 103, 47,
            69, 172, 56, 28, 96, 127, 252, 163, 236, 57, 46, 26, 79, 128, 28, 171, 39, 179, 177, 22, 224, 44, 9, 228, 68, 209, 224, 189, 199, 146, 32, 225, 239, 27, 8, 113, 179, 9, 66, 20,
            171, 33, 193, 98, 41, 144, 82, 214, 108, 120, 248, 228, 171, 34, 171, 96, 39, 197, 79, 242, 40, 173, 143, 72, 154, 209, 93, 142, 123, 148, 227, 227, 21, 246, 121, 82, 23, 133, 26, 5,
            252, 169, 152, 255, 71, 88, 121, 69, 28, 37, 99, 90, 164, 76, 192, 150, 59, 150, 140, 2, 189, 174, 87, 172, 232, 186, 163, 211, 160, 198, 47, 116, 29, 136, 160, 96, 190, 2, 199, 176,
            104, 31, 218, 192, 77, 109, 160, 50, 52, 196, 114, 149, 193, 207, 117, 251, 1, 86, 49, 37, 12, 234, 108, 17, 229, 36, 217, 64, 73, 164, 223, 10, 136, 114, 45, 181, 204, 184, 218, 232,
            192, 129, 228, 121, 198, 18, 62, 64, 53, 199, 160, 199, 203, 190, 40, 92, 198, 148, 37, 137, 115, 98, 4, 195, 129, 160, 4, 60, 252, 35, 30, 226, 181, 9, 91, 193, 143, 11, 35, 115,
            176, 248, 90, 150, 215, 112, 240, 30, 1, 86, 26, 137, 123, 204, 14, 112, 192, 5, 3, 48, 95, 215, 14, 39, 11, 86, 219, 169, 102, 174, 196, 125, 117, 35, 207, 147, 198, 49, 198, 216,
            232, 238, 99, 35, 159, 191, 39, 199, 212, 218, 214, 80, 223, 49, 20, 98, 70, 119, 40, 26, 112, 214, 149, 164, 66, 108, 181, 73, 210, 182, 197, 162, 82, 66, 88, 100, 131, 1, 61, 252,
            129, 48, 29, 58, 197, 98, 19, 215, 141, 31, 130, 16, 115, 109, 37, 176, 163, 183, 86, 107, 48, 246, 53, 91, 181, 44, 248, 64, 6, 208, 28, 250, 158, 29, 174, 132, 130, 213, 88, 150,
            150, 17, 255, 32, 131, 163, 55, 233, 31, 178, 97, 141, 165, 32, 251, 19, 123, 150, 36, 221, 86, 215, 138, 249, 101, 11, 39, 26, 4, 150, 232, 104, 155, 217, 252, 216, 47, 4, 146, 199,
            167, 205, 51, 90, 91, 205, 211, 154, 180, 1, 219, 1, 19, 233, 19, 95, 70, 248, 102, 247, 145, 39, 5, 202, 9, 125, 248, 53, 156, 233, 149, 196, 146, 140, 254, 4, 32, 39, 29, 228,
            113, 210, 98, 125, 79, 8, 216, 164, 232, 237, 85, 113, 211, 16, 229, 171, 180, 76, 27, 243, 229, 137, 54, 2, 190, 246, 130, 218, 196, 225, 192, 131, 84, 53, 125, 91, 81, 77, 166, 70,
            187, 44, 110, 167, 122, 99, 76, 163, 200, 244, 253, 85, 251, 137, 64, 41, 37, 54, 253, 157, 8, 46, 107, 173, 13, 214, 10, 147, 191, 55, 45, 216, 198, 231, 179, 56, 179, 202, 38, 129,
            152, 40, 203, 28, 201, 25, 178, 200, 0, 192, 84, 20, 220, 161, 193, 141, 39, 143, 9, 243, 171, 244, 148, 78, 59, 65, 64, 167, 107, 116, 230, 228, 43, 159, 138, 77, 13, 110, 248, 193,
            193, 180, 143, 209, 119, 168, 254, 40, 4, 142, 181, 44, 72, 35, 30, 17, 25, 15, 31, 24, 165, 52, 88, 152, 244, 249, 239, 25, 155, 63, 229, 102, 249, 212, 163, 148, 200, 253, 152, 29,
            109, 162, 108, 182, 113, 130, 65, 30, 242, 183, 239, 44, 91, 182, 28, 164, 240, 2, 54, 118, 23, 84, 91, 145, 165, 193, 238, 106, 52, 154, 129, 76, 181, 45, 173, 146, 51, 202, 132, 234,
            200, 173, 148, 62, 51, 118, 238, 201, 145, 224, 143, 218, 113, 54, 56, 139, 145, 157, 54, 240, 81, 223, 150, 84, 82, 15, 148, 19, 224, 109, 28, 117, 14, 25, 58, 244, 108, 90, 183, 99,
            80, 210, 49, 47, 227, 156, 182, 156, 175, 73, 244, 146, 73, 139, 60, 17, 138, 213, 163, 86, 118, 40, 221, 247, 249, 130, 99, 45, 95, 133, 116, 43, 110, 130, 122, 194, 13, 205, 113, 227,
            4, 165, 3, 184, 95, 142, 91, 7, 119, 252, 217, 170, 47, 222, 151, 147, 89, 86, 218, 194, 196, 86, 53, 233, 86, 162, 178, 175, 82, 86, 223, 181, 201, 53, 197, 151, 113, 125, 162, 108,
            217, 158, 204, 132, 40, 59, 83, 141, 115, 232, 67, 77, 190, 61, 199, 253, 165, 105, 232, 179, 244, 204, 205, 224, 115, 210, 75, 187, 126, 235, 84, 181, 56, 89, 211, 104, 126, 174, 177, 89,
            164, 179, 40, 132, 104, 127, 53, 254, 92, 53, 148, 155, 18, 206, 248, 93, 19, 249, 28, 159, 102, 244, 8, 203, 25, 27, 129, 115, 29, 172, 79, 219, 208, 135, 180, 140, 143, 44, 13, 205,
            177, 167, 46, 8, 226, 157, 200, 88, 80, 249, 5, 187, 241, 150, 210, 12, 45, 225, 90, 215, 151, 145, 29, 250, 77, 208, 126, 185, 149, 160, 194, 19, 223, 114, 228, 148, 138, 114, 150, 220,
            24, 181, 198, 48, 94, 171, 24, 26, 113, 70, 231, 59, 213, 89, 124, 6, 139, 151, 131, 91, 185, 142, 169, 107, 146, 7, 170, 21, 65, 111, 46, 242, 195, 87, 240, 171, 137, 115, 158, 72,
            241, 179, 136, 245, 226, 163, 138, 85, 169, 120, 196, 19, 198, 86, 114, 30, 144, 133, 62, 27, 33, 63, 35, 110, 76, 146, 167, 88, 89, 176, 74, 224, 18, 197, 250, 191, 28, 28, 109, 248,
            232, 78, 39, 195, 185, 50, 208, 126, 29, 232, 184, 241, 110, 229, 164, 138, 165, 90, 173, 51, 227, 42, 47, 232, 151, 111, 221, 63, 18, 179, 19, 108, 67, 47, 28, 182, 147, 153, 138, 167,
            125, 56, 185, 108, 217, 245, 21, 153, 81, 116, 14, 119, 234, 111, 148, 88, 118, 67, 252, 227, 42, 225, 15, 4, 115, 56, 14, 19, 217, 90, 47, 15, 14, 219, 209, 131, 114, 73, 190, 25,
            185, 182, 178, 134, 169, 40, 114, 249, 211, 92, 173, 240, 124, 119, 78, 205, 79, 171, 151, 230, 245, 234, 202, 27, 173, 210, 155, 232, 55, 188, 236, 47, 18, 42, 219, 42, 77, 245, 221, 21,
            87, 232, 33, 46, 119, 196, 220, 36, 32, 12, 8, 255, 0, 32, 141, 147, 248,
        ]
        var expected: [UInt8] = []
        var x: UInt32 = 12345
        for _ in 0..<3000 {
            x = (x &* 1_103_515_245 &+ 12345) & 0x7fff_ffff
            expected.append(97 + UInt8((x >> 16) % 7))
        }
        XCTAssertEqual(try Inflate.zlib(compressed), expected)
        XCTAssertThrowsError(try Inflate.zlib(Array(compressed.prefix(100))))
    }

    func testAnIdentityTableChangesNothing() throws {
        let text = Self.rgbTable(divisions: 9) { ($0, $1, $2) }
        let table = try XCTUnwrap(ProfileTables.rgbTable(text))
        XCTAssertEqual(table.divisions, 9)
        // Colours inside the table's gamut (sRGB): outside it, a table that clips clips them.
        let fromSRGB = ProfileTables.toProPhoto(0)
        for srgb in [[0.2, 0.3, 0.4], [0.8, 0.1, 0.05], [0.5, 0.5, 0.5]] {
            let p = ProfileTables.times(fromSRGB, srgb)
            let color = (p[0], p[1], p[2])
            var (r, g, b) = color
            table.apply(&r, &g, &b, amount: 1)
            XCTAssertEqual(r, color.0, accuracy: 0.002)
            XCTAssertEqual(g, color.1, accuracy: 0.002)
            XCTAssertEqual(b, color.2, accuracy: 0.002)
        }
    }

    func testATableAppliesAtItsAmount() throws {
        // Swaps red and blue, in sRGB primaries and encoding.
        let table = try XCTUnwrap(ProfileTables.rgbTable(Self.rgbTable(divisions: 17) { ($2, $1, $0) }))
        let toSRGB = ProfileTables.fromProPhoto(0)
        let fromSRGB = ProfileTables.toProPhoto(0)
        let srgb = [0.6, 0.3, 0.1]
        func proPhoto(_ c: [Double]) -> (Double, Double, Double) {
            (fromSRGB[0] * c[0] + fromSRGB[1] * c[1] + fromSRGB[2] * c[2], fromSRGB[3] * c[0] + fromSRGB[4] * c[1] + fromSRGB[5] * c[2], fromSRGB[6] * c[0] + fromSRGB[7] * c[1] + fromSRGB[8] * c[2])
        }
        var (r, g, b) = proPhoto(srgb)
        table.apply(&r, &g, &b, amount: 1)
        let out = [toSRGB[0] * r + toSRGB[1] * g + toSRGB[2] * b, toSRGB[3] * r + toSRGB[4] * g + toSRGB[5] * b, toSRGB[6] * r + toSRGB[7] * g + toSRGB[8] * b]
        XCTAssertEqual(out[0], 0.1, accuracy: 0.01)
        XCTAssertEqual(out[1], 0.3, accuracy: 0.01)
        XCTAssertEqual(out[2], 0.6, accuracy: 0.01)
        var (r0, g0, b0) = proPhoto(srgb)
        let before = (r0, g0, b0)
        table.apply(&r0, &g0, &b0, amount: 0)
        XCTAssertEqual(r0, before.0, accuracy: 1e-6)
        XCTAssertEqual(b0, before.2, accuracy: 1e-6)
    }

    func testALookTableTurnsHues() throws {
        let table = try XCTUnwrap(ProfileTables.lookTable(Self.lookTable(shift: 60)))
        var (r, g, b) = (0.8, 0.1, 0.1)
        table.apply(&r, &g, &b, amount: 1)
        XCTAssertEqual(r, g, accuracy: 0.01, "red turned 60° is yellow")
        XCTAssertGreaterThan(r, b + 0.5)
    }

    func testConvertingBetweenPrimariesRoundTrips() {
        for primaries in 0..<5 {
            let m = ProfileTables.multiply(ProfileTables.fromProPhoto(primaries), ProfileTables.toProPhoto(primaries))
            for index in 0..<9 { XCTAssertEqual(m[index], index % 4 == 0 ? 1 : 0, accuracy: 1e-9) }
        }
        // White stays white.
        let toSRGB = ProfileTables.fromProPhoto(0)
        XCTAssertEqual(toSRGB[0] + toSRGB[1] + toSRGB[2], 1, accuracy: 1e-3)
    }

    // MARK: From a preset to a render

    func testTablesOutliveTheAppInTheirFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("profiles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = ProfileLibrary()
        writer.folder = folder
        let id = writer.add(rgbTable: "abc", lookTable: nil)
        XCTAssertEqual(id, writer.add(rgbTable: "abc", lookTable: nil), "the same tables, the same id")
        let reader = ProfileLibrary()
        reader.folder = folder
        XCTAssertEqual(reader.tables(id)?.rgbTable, "abc")
        XCTAssertNil(reader.tables("../../etc"))
    }
}

extension CreativeProfileTests {
    func testAPresetsCreativeProfileTravelsWithItsLook() throws {
        let table = Self.rgbTable(divisions: 9) { ($0 * 0.9, $1, min(1, $2 * 1.1)) }
        let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:Contrast2012="+10">
               <crs:Name><rdf:Alt><rdf:li xml:lang="x-default">Cool Film</rdf:li></rdf:Alt></crs:Name>
               <crs:Look>
                <rdf:Description crs:Name="Cool Film Profile" crs:Amount="0.8">
                 <crs:Parameters>
                  <rdf:Description crs:RGBTable="ABC123" crs:Table_ABC123="\(table)"/>
                 </crs:Parameters>
                </rdf:Description>
               </crs:Look>
              </rdf:Description>
             </rdf:RDF>
            </x:xmpmeta>
            """
        let preset = try PresetImport.read(Data(xmp.utf8), fileName: "cool.xmp")
        let profile = try XCTUnwrap(preset.look.profile)
        XCTAssertEqual(profile.name, "Cool Film Profile")
        XCTAssertEqual(profile.amount, 0.8)
        XCTAssertTrue(profile.isUsable)
        XCTAssertFalse(preset.unsupported.contains { $0.hasPrefix("Table_") })

        let state = preset.look.applied(to: EditingState(), defaults: PhotoDefaults())
        XCTAssertEqual(state.profile, profile)
        XCTAssertLessThan(try XCTUnwrap(state.json["profile"]).text().count, 120, "the state names the tables, it does not hold them")
        XCTAssertEqual(try EditingState(json: state.json), state)
        let cube = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, camera: "").stages.lazy.compactMap { stage -> RenderPlan.Cube? in
            if case .creativeProfile(let cube) = stage { return cube }
            return nil
        }.first
        XCTAssertEqual(cube?.size, 33)
        XCTAssertEqual(cube?.values.count, 33 * 33 * 33 * 3)

        var reset = state
        try reset.reset(section: "profile", defaults: PhotoDefaults())
        XCTAssertNil(reset.profile)
        // A look saved from the photo keeps it.
        XCTAssertEqual(Look(state: state, defaults: PhotoDefaults()).profile, profile)
    }

}
