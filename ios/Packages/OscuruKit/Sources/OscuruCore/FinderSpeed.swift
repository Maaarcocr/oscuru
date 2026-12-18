import Dispatch
import Foundation

extension Finder {
    /// How long this finder takes on this device, the same steps for every finder so they compare:
    /// the first mask after its models are let go (opening them included), then each mask on a new
    /// photo (one the finder has not read yet: a model that reads a photo once for all its masks
    /// pays that each time here), all three on one new photo, and taps, the first on a new photo
    /// and then more in it. `picture` is varied a little for each new photo. `step` hears each
    /// step as it starts.
    public func speedTest(picture: FinderPicture, rounds: Int = 3, step: (String) -> Void = { _ in }) -> String {
        func seconds(_ value: Double) -> String { String(format: "%.2f s", value) }
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        func time(_ work: () -> Void) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            work()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        }
        var made = 0
        /// A photo this finder has not seen: the picture with one pixel changed.
        func newPhoto() -> FinderPicture {
            made += 1
            var rgb = picture.rgb
            rgb[made % rgb.count] = rgb[made % rgb.count] &+ 1
            return FinderPicture(width: picture.width, height: picture.height, rgb: rgb)
        }
        var lines = [name]

        step("opening the models")
        letGo()
        let cold = newPhoto()
        lines.append("First mask from cold (opening the models): \(seconds(time { _ = people(in: cold) }))")

        let kinds: [(String, String, (FinderPicture) -> Void)] = [
            ("people", "People", { _ = self.people(in: $0) }),
            ("the sky", "Sky", { _ = self.sky(in: $0) }),
            ("the subject", "Subject", { _ = self.subject(in: $0) }),
        ]
        for (what, title, find) in kinds {
            step("finding \(what)")
            lines.append("\(title) on a new photo: \(seconds(median((0..<rounds).map { _ in let photo = newPhoto(); return time { find(photo) } })))")
        }
        step("all three")
        lines.append("All three on a new photo: \(seconds(median((0..<rounds).map { _ in let photo = newPhoto(); return time { kinds.forEach { $0.2(photo) } } })))")

        step("tapping")
        let taps: [([[Double]], [[Double]])] = [([[0.5, 0.5]], []), ([[0.3, 0.6]], []), ([[0.7, 0.4]], [[0.6, 0.4]]), ([[0.5, 0.8]], [[0.5, 0.6]])]
        var first: [Double] = []
        var more: [Double] = []
        for _ in 0..<rounds {
            let photo = newPhoto()
            for (index, (points, exclude)) in taps.enumerated() {
                let duration = time { _ = object(in: photo, points: points, exclude: exclude) }
                if index == 0 { first.append(duration) } else { more.append(duration) }
            }
        }
        lines.append("First tap on a new photo: \(seconds(median(first))), then each tap \(seconds(median(more)))")
        letGo()
        return lines.joined(separator: "\n")
    }
}
