import Foundation
import Observation
import OscuruCore
import XCTest

@testable import OscuruFlow

/// Styles: made from a Lightroom preset (opened from outside the app, or attached in the
/// conversation that makes styles), made from words, put on photos, renamed and deleted.
@MainActor
final class StyleJourneys: Journey {
    func testAPresetOpenedFromOutsideBecomesAStyle() async throws {
        await begin()
        await add(["Lake.dng"])
        await act("back")
        await act("openPresetFile", ["path": .string(fixtures.samplePreset())])
        XCTAssertEqual(focus.name, "style.conversation")
        XCTAssertEqual(state("style", "name"), "Faded Summer")
        XCTAssertEqual(app.styles.map(\.name), ["Faded Summer"])
        // The conversation is on a working copy of the photo: the photo itself has not changed.
        let changes = try XCTUnwrap(focus.state["changes"]?["develop"]?.objectValue)
        XCTAssertEqual(changes["Contrast2012"], -15)
        XCTAssertEqual(app.library.photos[0].state, EditingState(defaults: app.library.photos[0].info.defaults))
        // The assistant is told what did not carry over, for when the person asks it to refine.
        XCTAssertNotNil(conversation?.editor.intent)

        await act("done")
        XCTAssertEqual(focus.name, "home")
        XCTAssertEqual(state("home", "styles")?.arrayValue?.count, 1)
        // The working copy is let go once the style screen closes.
        XCTAssertEqual(fixtures.engine.openIDs, [])
    }

    func testAPresetOpenedWhileAStyleIsBeingMadeWaitsForIt() async throws {
        await begin()
        await add(["Lake.dng"])
        await act("back")
        await act("newStyle")
        XCTAssertEqual(focus.name, "style.conversation")
        await act("openPresetFile", ["path": .string(fixtures.samplePreset(named: "Second"))])
        // Still the first style's conversation.
        XCTAssertNil(state("style", "name"))
        XCTAssertEqual(app.styles, [])
        await act("done")
        XCTAssertEqual(focus.name, "style.conversation")
        XCTAssertEqual(state("style", "name"), "Second")
    }

    func testAFileThatIsNotAPresetIsSaidToBe() async {
        await begin()
        let path = fixtures.sample("Notes.xmp")
        await act("openPresetFile", ["path": .string(path)])
        XCTAssertEqual(state("home", "unreadablePreset"), "Notes.xmp")
        XCTAssertEqual(focus.actions.map(\.name), ["dismissProblem"])
        await act("dismissProblem")
        XCTAssertNil(state("home", "unreadablePreset"))
    }

    func testAPresetAttachedInTheConversationBecomesTheStyle() async throws {
        await begin()
        await add(["Lake.dng"])
        await act("back")
        await act("newStyle")
        await act("attachPreset")
        XCTAssertEqual(focus.name, "request")
        XCTAssertEqual(focus.state["kind"], "preset")
        // A screen drawing the style's name hears it change (the title shows it).
        guard case .newStyle(let making)? = app.sheet else { return XCTFail("the style is being made") }
        let renamed = Renamed()
        withObservationTracking { _ = making.name } onChange: { renamed.heard = true }
        await act("pick", ["paths": [.string(fixtures.samplePreset())]])
        XCTAssertEqual(focus.name, "style.conversation")
        XCTAssertEqual(state("style", "name"), "Faded Summer")
        XCTAssertTrue(renamed.heard, "the name is observed")

        // One that cannot be read is said to be, and nothing changes.
        await act("attachPreset")
        await act("pick", ["paths": [.string(fixtures.sample("Broken.xmp"))]])
        XCTAssertEqual(focus.state["unreadablePreset"], "Broken.xmp")
        XCTAssertEqual(app.styles.count, 1)
    }

    /// A DNG shared from Lightroom, picked in the conversation that makes styles: only the preset
    /// embedded in it is kept, as a style, and the library gains no photo.
    func testADNGPickedAsAPresetKeepsOnlyItsPreset() async throws {
        await begin()
        await add(["Lake.dng"])
        await act("back")
        await act("newStyle")
        await act("attachPreset")
        await act("pick", ["paths": [.string(fixtures.sampleDNGPreset())]])
        XCTAssertEqual(state("style", "name"), "Winter Light")
        await act("done")
        XCTAssertEqual(focus.name, "home")
        XCTAssertEqual(app.styles.map(\.name), ["Winter Light"])
        XCTAssertEqual(app.library.photos.count, 1, "the DNG is not added as a photo")
    }

    func testAStyleIsMadeFromWordsAndPicturesThenPutOnPhotos() async throws {
        await begin()
        let ids = await add(["One.dng", "Two.jpg", "Three.dng"])
        XCTAssertEqual(focus.name, "home", "several photos stay in the library")
        await act("newStyle")
        await act("attachPictures")
        XCTAssertEqual(focus.state["kind"], "references(max: 5)")
        await act("pick", ["paths": [.string(fixtures.sample("look.jpg"))]])
        XCTAssertEqual(focus.state["attached"], 1)
        await act("send")
        XCTAssertEqual(focus.state["attached"], 0)
        let style = try XCTUnwrap(app.styles.first)
        XCTAssertEqual(style.name, "Golden Hour")
        XCTAssertEqual(state("style", "name"), "Golden Hour")
        await act("done")

        // Put on two photos chosen in the library.
        await act("useStyle", ["id": .string(style.id)])
        XCTAssertEqual(state("home", "applying"), .string(style.id))
        XCTAssertFalse(offers("applyStyle"), "nothing chosen yet")
        await act("toggle", ["id": .string(ids[0])])
        await act("toggle", ["id": .string(ids[2])])
        await act("applyStyle")
        XCTAssertNil(state("home", "selection"))
        let edited = app.library.photos.filter { $0.state != EditingState(defaults: $0.info.defaults) }.map(\.id)
        XCTAssertEqual(Set(edited), [ids[0], ids[2]])
        XCTAssertEqual(fixtures.engine.openIDs, [])

        await act("renameStyle", ["id": .string(style.id)])
        XCTAssertEqual(state("home", "styleName"), "Golden Hour")
        await act("setStyleName", ["name": "Evening"])
        await act("confirmRename")
        XCTAssertEqual(app.styles.map(\.name), ["Evening"])
        await act("deleteStyle", ["id": .string(style.id)])
        XCTAssertEqual(app.styles, [])
    }

    func testMakingAStyleNeedsAPhoto() async {
        await begin()
        await act("newStyle")
        XCTAssertEqual(focus.name, "style")
        XCTAssertEqual(focus.state["problem"], "needsPhotos")
        await act("dismiss")
        XCTAssertEqual(focus.name, "home")
    }
}

private final class Renamed: @unchecked Sendable {
    var heard = false
}
