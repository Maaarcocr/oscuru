import Foundation

extension RawNegative {
    /// RAF stores equally spaced or equal-area samples in fractions of
    /// the crop diagonal. Project them onto the existing radial opcodes.
    package mutating func applyRAFOptics(distortion: [Double], illumination: [Double]) {
        guard isXTrans, opcodes3.isEmpty else { return }
        let crop = defaultCrop
        let diagonal = hypot(crop.width, crop.height) / 2
        let cx = crop.x + crop.width / 2, cy = crop.y + crop.height / 2
        let centre = (cx / Double(width), cy / Double(height))
        let radius = hypot(max(cx, Double(width) - cx), max(cy, Double(height) - cy))
        func fit(_ table: [Double], gain: Bool) -> [Double]? {
            guard table.count == 19 || table.count == 23 else { return nil }
            let n = (table.count - 1) / 2
            guard abs(table[0] * Double(n) - diagonal) < 2 else { return nil }
            // Strong vignetting is corrected even with external profiles off.
            // Avoid adding gain to lenses whose corner falloff is below 10%.
            if gain && table.suffix(n).min()! > 90 { return nil }
            var terms = [Double](), targets = [Double]()
            for i in 1...n {
                let r = table[i], y = table[n + i]
                guard (0...1.1).contains(r), i == 1 || r > table[i - 1],
                      gain ? (35...110).contains(y) : (-15...15).contains(y) else { return nil }
                let s = pow(r * diagonal / radius, 2)
                terms.append(contentsOf: [s, s*s, s*s*s])
                targets.append(gain ? 100 / y - 1 : y / 100)
            }
            let m = RawMatrix(rows: n, columns: 3, values: terms)
            guard let inverse = m.inverted() else { return nil }
            let k = inverse * targets
            guard zip(m * k, targets).allSatisfy({ abs($0 - $1) < (gain ? 0.05 : 0.002) }) else { return nil }
            for i in 0...16 {
                let s = Double(i) / 16
                let value = 1 + s * (k[0] + s * (k[1] + s * k[2]))
                guard (0.8...3).contains(value) else { return nil }
                if !gain {
                    let slope = value + 2 * s * (k[0] + s * (2 * k[1] + s * 3 * k[2]))
                    guard (0.4...2).contains(slope) else { return nil }
                }
            }
            return k
        }
        if let k = fit(illumination, gain: true) {
            // A shared radial gain commutes with WB. Apply on the camera
            // planes before the warp, avoiding a full extra sensor allocation.
            opcodes3.append(RawOpcode(id: 3, version: 0x01030000, optional: false, skipForPreview: false,
                operation: .fixVignetteRadial(coefficients: k + [0, 0], centre: centre)))
        }
        if let k = fit(distortion, gain: false), k != [0, 0, 0] {
            let s = pow(min(crop.width, crop.height) / (2 * radius), 2)
            let zoom = 1 + s * (k[0] + s * (k[1] + s * k[2]))
            let plane = LensWarp.Plane(radial: ([1] + k).map { $0 / zoom }, tangential: [0, 0])
            let warp = LensWarp(planes: [plane], centre: centre, kind: .rectilinear)
            opcodes3.append(RawOpcode(id: 1, version: 0x01030000, optional: false, skipForPreview: false,
                operation: .warpRectilinear(warp)))
        }
    }
}
