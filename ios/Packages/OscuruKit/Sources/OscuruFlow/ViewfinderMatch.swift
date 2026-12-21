import Foundation
import OscuruCore

/// A shot opened as bright as the camera's viewfinder showed it. Some phones' RAW frames sit stops
/// below what their viewfinder shows, by a gap no curve of the light predicts (the engine's tone
/// depends on the scene), so the engine's own small picture of the open photo is measured, and the
/// exposure added to the file's baseline (`PhotoDefaults.baselineExposure`) is found by secant
/// steps: a few small renders of the photo already open, nothing read again.
enum ViewfinderMatch {
    /// The stops to add for the photo open under `id` to show `shown`, the viewfinder's median luma
    /// (0 to 1, as encoded; a median, since a phone's viewfinder draws a bright screen or sky in the
    /// frame its own way), and how many renders that took. Nil when the viewfinder was too dark or
    /// too bright to go by, or the photo can't be drawn.
    static func stops(engine: any PhotoEngine, id: String, defaults: PhotoDefaults, shown: Double) -> (stops: Double, renders: Int)? {
        guard shown > 0.02, shown < 0.98 else { return nil }
        var renders = 0
        func level(_ ev: Double) throws -> Double {
            var defaults = defaults
            defaults.baselineExposure = ev
            let bitmap = try engine.bitmap(id: id, state: EditingState(defaults: defaults), defaults: defaults)
            renders += 1
            return medianLuma(bitmap.pixels)
        }
        do {
            let target = log(shown)
            var (e0, f0) = (0.0, log(max(try level(0), 1e-4)) - target)
            var e1 = e0, f1 = f0
            if abs(f0) > 0.03 {
                // An encoded median moves about 0.45 stops per stop of light in the mid-tones.
                e1 = min(max(-f0 / log(2) / 0.45, -4), 4)
                f1 = log(max(try level(e1), 1e-4)) - target
                while abs(f1) > 0.03, renders < 6, f1 != f0 {
                    let e2 = min(max(e1 - f1 * (e1 - e0) / (f1 - f0), -5), 5)
                    (e0, f0) = (e1, f1)
                    e1 = e2
                    f1 = log(max(try level(e1), 1e-4)) - target
                }
            }
            return (abs(e1) > 0.02 ? e1 : 0, renders)
        } catch {
            return nil
        }
    }

    /// The median luma of sRGB RGBA8 pixels, 0 to 1, as a viewfinder's is measured.
    static func medianLuma(_ pixels: Data) -> Double {
        pixels.withUnsafeBytes { raw -> Double in
            let p = raw.bindMemory(to: UInt8.self)
            var histogram = [Int](repeating: 0, count: 256)
            var i = 0
            while i + 3 < p.count {
                let luma = 0.299 * Double(p[i]) + 0.587 * Double(p[i + 1]) + 0.114 * Double(p[i + 2])
                histogram[min(255, Int(luma.rounded()))] += 1
                i += 4
            }
            let count = p.count / 4
            guard count > 0 else { return 0 }
            var below = 0
            let median = (0..<256).first { below += histogram[$0]; return below * 2 >= count } ?? 0
            return Double(median) / 255
        }
    }
}
