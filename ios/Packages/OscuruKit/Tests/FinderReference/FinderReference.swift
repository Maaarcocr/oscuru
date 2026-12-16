import Foundation
import OscuruCore

/// The reference photos masks are scored on (ios/Tests/MaskReference): photos with masks people
/// drew of their people, sky, main subject and some of their things, and where to tap each thing.
/// `score` runs a `Finder` over all of them, so every finder is judged the same way.
public enum FinderReference {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case subject, people, sky, object
    }

    /// What the phone's own finder (`VisionFinder`, Vision and the depth model's sky) scored on CI's
    /// Macs (Xcode 27, 16 December 2026): what another finder is measured against. Its objects score
    /// low because Vision's selection falls apart when a point to leave out is given (IoU 0.15 on
    /// those 42 taps, 0.68 on the 22 without).
    public static let vision: [Kind: (iou: Double, edges: Double)] = [
        .subject: (0.900, 0.835), .people: (0.671, 0.678), .sky: (0.797, 0.717), .object: (0.331, 0.322),
    ]

    /// One thing to tap, and its true mask.
    public struct Tap: Sendable {
        public let category: String
        public let points: [[Double]]
        public let exclude: [[Double]]
        public let truth: [Bool]
    }

    public struct Photo: Sendable {
        public let name: String
        public let picture: FinderPicture
        /// True masks over the picture; for people and sky an empty one where there is none.
        public let people: [Bool]
        public let sky: [Bool]
        /// Only on photos with one clear subject.
        public let subject: [Bool]?
        public let taps: [Tap]
    }

    /// The folder: ios/Tests/MaskReference.
    public static let folder: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Tests/MaskReference")

    private struct Entry: Decodable {
        struct Object: Decodable {
            let category: String
            let points: [[Double]]
            let exclude: [[Double]]
            let mask: String
        }
        let photo: String
        let people: String?
        let sky: String?
        let subject: String?
        let objects: [Object]
    }

    /// Every photo, with its masks.
    public static func load() throws -> [Photo] {
        let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: folder.appendingPathComponent("manifest.json")))
        return try entries.map { entry in
            let png = try PNGPicture(data: Data(contentsOf: folder.appendingPathComponent(entry.photo)))
            let picture = FinderPicture(width: png.width, height: png.height, rgb: png.rgb)
            func mask(_ name: String?) throws -> [Bool] {
                guard let name else { return [Bool](repeating: false, count: png.width * png.height) }
                let mask = try PNGPicture(data: Data(contentsOf: folder.appendingPathComponent(name)))
                precondition(mask.width == png.width && mask.height == png.height, "\(name) is not the size of its photo")
                return mask.grey.map { $0 >= 0.5 }
            }
            return Photo(
                name: entry.photo, picture: picture, people: try mask(entry.people), sky: try mask(entry.sky),
                subject: try entry.subject.map { try mask($0) },
                taps: try entry.objects.map { Tap(category: $0.category, points: $0.points, exclude: $0.exclude, truth: try mask($0.mask)) })
        }
    }

    /// One case's score, and how long the finder took.
    public struct Case: Codable, Sendable {
        public let kind: Kind
        public let name: String
        public let score: MaskScore
        public let seconds: Double
    }

    public struct Report: Codable, Sendable {
        public let finder: String
        public let cases: [Case]

        public func scores(_ kind: Kind) -> MaskScores { MaskScores(cases.filter { $0.kind == kind }.map(\.score)) }

        /// The median time one case of the kind took.
        public func seconds(_ kind: Kind) -> Double {
            let times = cases.filter { $0.kind == kind }.map(\.seconds).sorted()
            return times.isEmpty ? 0 : times[times.count / 2]
        }

        public var described: String {
            Kind.allCases.filter { kind in cases.contains { $0.kind == kind } }.map { kind in
                "\(finder) \(kind.rawValue): \(scores(kind).described), median \(Int((seconds(kind) * 1000).rounded())) ms"
            }.joined(separator: "\n")
        }
    }

    /// `finder` over every photo, for each of `kinds`. With OSCURU_MASK_REPORT set, every case's
    /// score is printed; with it naming a folder, the report is also written there as JSON.
    public static func score(_ finder: Finder, kinds: Set<Kind> = Set(Kind.allCases), photos: [Photo]? = nil) throws -> Report {
        let photos = try photos ?? load()
        var cases: [Case] = []
        func run(_ kind: Kind, _ name: String, _ truth: [Bool], _ picture: FinderPicture, _ find: () -> ReferenceMatte?) {
            let start = Date()
            let matte = find()
            let seconds = Date().timeIntervalSince(start)
            cases.append(Case(kind: kind, name: name, score: MaskScore(truth: truth, width: picture.width, height: picture.height, matte: matte), seconds: seconds))
        }
        for photo in photos {
            let picture = photo.picture
            if kinds.contains(.subject), let truth = photo.subject { run(.subject, photo.name, truth, picture) { finder.subject(in: picture) } }
            if kinds.contains(.people) { run(.people, photo.name, photo.people, picture) { finder.people(in: picture) } }
            if kinds.contains(.sky) { run(.sky, photo.name, photo.sky, picture) { finder.sky(in: picture) } }
            if kinds.contains(.object) {
                for (index, tap) in photo.taps.enumerated() {
                    run(.object, "\(photo.name) #\(index + 1) \(tap.category)", tap.truth, picture) {
                        finder.object(in: picture, points: tap.points, exclude: tap.exclude)
                    }
                }
            }
        }
        let report = Report(finder: finder.name, cases: cases)
        if let setting = ProcessInfo.processInfo.environment["OSCURU_MASK_REPORT"] {
            for item in cases {
                let score = item.score
                print(String(format: "MASK %@ %@ %@: IoU %.3f edges %.3f error %.4f truth %@ found %@ %.0f ms", finder.name, item.kind.rawValue, item.name,
                    score.iou, score.edges, score.meanError, score.truthFound ? "yes" : "no", score.found ? "yes" : "no", item.seconds * 1000))
            }
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: setting, isDirectory: &isFolder), isFolder.boolValue {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(report).write(to: URL(fileURLWithPath: setting).appendingPathComponent("\(finder.name).json"))
            }
        }
        return report
    }
}
