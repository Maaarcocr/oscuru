import OscuruCore
import XCTest

final class GuideTests: XCTestCase {
    func testEveryTopicIsListedFoundAndNamedInTheAPI() {
        let topics = Guide.notes.map(\.topic)
        XCTAssertEqual(Set(topics).count, topics.count, "topics are unique")
        for note in Guide.notes {
            XCTAssertEqual(note.topic, note.topic.lowercased())
            XCTAssertFalse(note.text.isEmpty)
            XCTAssertTrue(Guide.index.contains("- \(note.topic): \(note.about)"))
            XCTAssertTrue(PhotoAPI.declarations.contains("\"\(note.topic)\""), "the API lists \(note.topic)")
            XCTAssertEqual(Guide.note(note.topic)?.topic, note.topic)
        }
        XCTAssertTrue(PhotoAPI.declarations.contains("guide(topic?: string): string;"))
    }

    func testTopicsAreMatchedLoosely() {
        XCTAssertEqual(Guide.note(" Skin ")?.topic, "skin")
        XCTAssertEqual(Guide.note("Black and white")?.topic, "black-and-white")
        XCTAssertEqual(Guide.note("mixedlight")?.topic, "mixed-light")
        XCTAssertNil(Guide.note("sky replacement"))
    }

    func testTheExamplesAreInTheirNote() {
        let text = Guide.note("examples")?.text ?? ""
        XCTAssertFalse(Guide.examples.isEmpty)
        for example in Guide.examples {
            XCTAssertTrue(text.contains(example.title))
            XCTAssertTrue(text.contains(example.code))
        }
    }

    func testThePromptPointsToTheGuide() {
        XCTAssertTrue(Prompt.system.contains("photo.guide()"))
    }
}
