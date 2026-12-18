import Foundation
import XCTest

@testable import FinderReference
@testable import OscuruCore

/// The scores finders are judged by, and the reference photos they are judged on.
final class MaskScoreTests: XCTestCase {
    /// A square of `size` at (x, y) in a 100 × 80 picture.
    private func square(_ x: Int, _ y: Int, _ size: Int) -> [Bool] {
        (0..<(100 * 80)).map { index in (x..<x + size).contains(index % 100) && (y..<y + size).contains(index / 100) }
    }

    private func matte(_ mask: [Bool]) -> ReferenceMatte { ReferenceMatte(width: 100, height: 80, values: mask.map { $0 ? 1 : 0 }) }

    func testAPerfectMatteScoresOneAndNothingScoresNothing() {
        let truth = square(20, 20, 30)
        let perfect = MaskScore(truth: truth, width: 100, height: 80, matte: matte(truth))
        XCTAssertEqual(perfect.iou, 1)
        XCTAssertEqual(perfect.edges, 1)
        XCTAssertEqual(perfect.meanError, 0)
        XCTAssertTrue(perfect.found && perfect.truthFound)
        let nothing = MaskScore(truth: truth, width: 100, height: 80, matte: nil)
        XCTAssertEqual(nothing.iou, 0)
        XCTAssertEqual(nothing.edges, 0)
        XCTAssertFalse(nothing.found)
        // Nothing to find, and nothing found: right on every count.
        let empty = MaskScore(truth: [Bool](repeating: false, count: 8000), width: 100, height: 80, matte: nil)
        XCTAssertEqual(empty.iou, 1)
        XCTAssertEqual(empty.edges, 1)
        XCTAssertFalse(empty.truthFound)
    }

    func testOverlapAndEdgesAreMeasuredAsTheyLie() {
        let truth = square(20, 20, 30)
        // Moved one pixel: within the edge tolerance (1.28 pixels here), overlapping 29 of 31 columns.
        let moved = MaskScore(truth: truth, width: 100, height: 80, matte: matte(square(21, 20, 30)))
        XCTAssertEqual(moved.iou, 29.0 / 31, accuracy: 1e-9)
        XCTAssertEqual(moved.edges, 1, accuracy: 1e-9)
        // Moved five pixels: the far edges miss.
        let far = MaskScore(truth: truth, width: 100, height: 80, matte: matte(square(25, 20, 30)))
        XCTAssertEqual(far.iou, 25.0 / 35, accuracy: 1e-9)
        XCTAssertLessThan(far.edges, 0.7)
        // A matte at half the size is brought to the picture's.
        let small = ReferenceMatte(width: 50, height: 40, values: (0..<2000).map { (10..<25).contains($0 % 50) && (10..<25).contains($0 / 50) ? 1 : 0 })
        XCTAssertEqual(MaskScore(truth: truth, width: 100, height: 80, matte: small).iou, 1, accuracy: 0.08)
    }

    func testDistancesAreEuclidean() {
        var set = [Bool](repeating: false, count: 7 * 5)
        set[2 * 7 + 3] = true
        let distances = MaskScore.distances(to: set, width: 7, height: 5)
        XCTAssertEqual(distances[2 * 7 + 3], 0)
        XCTAssertEqual(distances[0], (9.0 + 4.0).squareRoot(), accuracy: 1e-9)
        XCTAssertEqual(distances[4 * 7 + 6], (9.0 + 4.0).squareRoot(), accuracy: 1e-9)
        XCTAssertEqual(distances[2 * 7 + 0], 3, accuracy: 1e-9)
    }

    func testScoresSumUpMissesAndFalseFinds() {
        let truth = square(20, 20, 30)
        let none = [Bool](repeating: false, count: 8000)
        let scores = MaskScores([
            MaskScore(truth: truth, width: 100, height: 80, matte: matte(truth)),
            MaskScore(truth: truth, width: 100, height: 80, matte: nil),
            MaskScore(truth: none, width: 100, height: 80, matte: matte(truth)),
            MaskScore(truth: none, width: 100, height: 80, matte: nil),
        ])
        XCTAssertEqual(scores.cases, 4)
        XCTAssertEqual(scores.iou, 0.5)
        XCTAssertEqual(scores.missed, 1)
        XCTAssertEqual(scores.falseFinds, 1)
        XCTAssertEqual(scores.empty, 2)
    }

    /// A finder that answers with the true masks, as the reference photos give them.
    private final class Answers: Finder, @unchecked Sendable {
        let photos: [FinderReference.Photo]
        init(_ photos: [FinderReference.Photo]) { self.photos = photos }
        let name = "answers"
        func photo(_ picture: FinderPicture) -> FinderReference.Photo { photos.first { $0.picture == picture }! }
        func matte(_ mask: [Bool]?, _ picture: FinderPicture) -> ReferenceMatte? {
            guard let mask, mask.contains(true) else { return nil }
            return ReferenceMatte(width: picture.width, height: picture.height, values: mask.map { $0 ? 1 : 0 })
        }
        func subject(in picture: FinderPicture) -> ReferenceMatte? { matte(photo(picture).subject, picture) }
        func people(in picture: FinderPicture) -> ReferenceMatte? { matte(photo(picture).people, picture) }
        func sky(in picture: FinderPicture) -> ReferenceMatte? { matte(photo(picture).sky, picture) }
        func depth(in picture: FinderPicture) -> DepthMap? { nil }
        func object(in picture: FinderPicture, points: [[Double]], exclude: [[Double]]) -> ReferenceMatte? {
            matte(photo(picture).taps.first { $0.points == points }?.truth, picture)
        }
    }

    /// Every reference photo and mask reads, each tap lands inside its thing (and an excluded
    /// point outside it), and the true masks score perfectly.
    func testTheReferencePhotosReadAndTheirAnswersScorePerfectly() throws {
        let photos = try FinderReference.load()
        XCTAssertGreaterThanOrEqual(photos.count, 50)
        XCTAssertGreaterThanOrEqual(photos.filter { $0.subject != nil }.count, 15)
        XCTAssertGreaterThanOrEqual(photos.filter { $0.people.contains(true) }.count, 15)
        XCTAssertGreaterThanOrEqual(photos.filter { $0.sky.contains(true) }.count, 15)
        XCTAssertGreaterThanOrEqual(photos.flatMap(\.taps).count, 50)
        for photo in photos {
            XCTAssertLessThanOrEqual(max(photo.picture.width, photo.picture.height), 512)
            for tap in photo.taps {
                func at(_ point: [Double]) -> Bool {
                    let x = min(photo.picture.width - 1, Int(point[0] * Double(photo.picture.width)))
                    let y = min(photo.picture.height - 1, Int(point[1] * Double(photo.picture.height)))
                    return tap.truth[y * photo.picture.width + x]
                }
                XCTAssertTrue(tap.points.allSatisfy(at), "\(photo.name) \(tap.category): a tap outside its thing")
                XCTAssertFalse(tap.exclude.contains(where: at), "\(photo.name) \(tap.category): an excluded point inside its thing")
            }
        }
        let report = try FinderReference.score(Answers(photos), kinds: [.subject, .people, .sky, .object], photos: photos)
        for kind in FinderReference.Kind.allCases {
            let scores = report.scores(kind)
            XCTAssertEqual(scores.iou, 1, "\(kind)")
            XCTAssertEqual(scores.edges, 1, "\(kind)")
            XCTAssertEqual(scores.missed + scores.falseFinds, 0, "\(kind)")
        }
    }

    func testAPNGReadsAsItWasWritten() throws {
        // Pixels as another reader (Pillow) reads them.
        let photo = try PNGPicture(data: Data(contentsOf: FinderReference.folder.appendingPathComponent("coco-000000000885.png")))
        XCTAssertEqual([photo.width, photo.height, photo.channels], [512, 342, 3])
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(photo.bytes[((y * 512 + x) * 3)..<((y * 512 + x) * 3 + 3)]) }
        XCTAssertEqual(pixel(0, 0), [130, 106, 98])
        XCTAssertEqual(pixel(200, 100), [27, 45, 69])
        XCTAssertEqual(pixel(511, 341), [79, 96, 114])
        let mask = try PNGPicture(data: Data(contentsOf: FinderReference.folder.appendingPathComponent("coco-000000000885-people.png")))
        XCTAssertEqual(mask.channels, 1)
        XCTAssertEqual(Set(mask.bytes), [0, 255])
    }
}
