import Foundation
import OscuruCore
import XCTest

@testable import OscuruFlow

/// Photos: added, edited by the assistant, stopped and continued, versions restored, shared,
/// saved and deleted; the person's consent, credits and prompts on the way.
@MainActor
final class PhotoJourneys: Journey {
    func testTheAssistantEditsAPhoto() async throws {
        await begin()
        await add(["Lake.dng"])
        XCTAssertEqual(focus.name, "conversation", "a single photo opens at once")
        XCTAssertEqual(screen("photo")?.state["title"], "Lake")
        XCTAssertNotNil(focus.state["prompts"], "prompts show for a first instruction")
        await act("type", ["text": "Make it cinematic"])
        await act("send")
        let turns = try XCTUnwrap(focus.state["turns"]?.arrayValue)
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns[1]["text"], "Make it cinematic")
        XCTAssertEqual(turns[1]["steps"], ["applied", "applied"])
        XCTAssertEqual(turns[1]["status"], "done")
        XCTAssertEqual(focus.state["changes"]?["develop"]?["Highlights2012"], -45)
        XCTAssertNil(focus.state["prompts"], "not after the first instruction")
        XCTAssertGreaterThan(app.account.spentInTotal, 0)

        // The photo keeps its edit once it is left, and lets go of the engine.
        await act("back")
        XCTAssertEqual(focus.name, "home")
        XCTAssertEqual(state("home", "photos")?[0]?["edited"], true)
        XCTAssertEqual(app.engine.inUse, 0)
    }

    func testAPhotoIsReadOnce() async throws {
        await begin()
        let ids = await add(["Lake.dng"])
        // Added (its thumbnail drawn) and opened: read once.
        XCTAssertEqual(focus.name, "conversation")
        XCTAssertEqual(fixtures.engine.opened, 1)
        // Left and opened again, twice: still the photo as read the first time.
        for _ in 0..<2 {
            await act("back")
            await settle()
            await act("open", ["id": .string(ids[0])])
            XCTAssertEqual(focus.name, "conversation")
        }
        XCTAssertEqual(fixtures.engine.opened, 1)
        // Letting go (short of memory) closes it in the engine once nothing shows it.
        await act("back")
        await settle()
        XCTAssertEqual(fixtures.engine.openIDs.count, 1)
        app.engine.letGo()
        XCTAssertEqual(fixtures.engine.openIDs, [])
    }

    func testStopAndContinue() async throws {
        await begin(modelDelay: 0.5)
        await add(["Lake.dng"])
        await act("type", ["text": "Make it cinematic"])
        try await driver.perform("send")
        XCTAssertTrue(offers("stop"))
        try await driver.perform("stop")
        await settle()
        XCTAssertEqual(focus.state["turns"]?[1]?["status"], "stopped")
        XCTAssertEqual(focus.state["canContinue"], true)
        await act("continue")
        XCTAssertEqual(focus.state["turns"]?.arrayValue?.last?["status"], "done")
        XCTAssertEqual(focus.state["canContinue"], false)
    }

    func testAVersionIsRestored() async throws {
        await begin()
        await add(["Lake.dng"])
        await act("type", ["text": "Make it cinematic"])
        await act("send")
        let original = try XCTUnwrap(focus.state["turns"]?[0]?["id"]?.stringValue)
        await act("openTurn", ["id": .string(original)])
        XCTAssertEqual(focus.name, "viewer")
        XCTAssertEqual(focus.state["current"], false)
        await act("restore")
        XCTAssertEqual(focus.name, "conversation")
        XCTAssertEqual(focus.state["changes"], [:])
        XCTAssertEqual(focus.state["turns"]?.arrayValue?.last?["kind"], "restore")
    }

    func testTheAssistantAsksOnceBeforeSeeingPhotos() async throws {
        await begin(consented: false)
        await add(["Lake.dng"])
        await act("type", ["text": "Brighter"])
        await act("send")
        XCTAssertEqual(focus.state["overlay"], "consent")
        XCTAssertEqual(focus.actions.map(\.name), ["allow", "notNow"])
        await act("notNow")
        XCTAssertEqual(focus.state["turns"]?.arrayValue?.count, 1, "nothing was sent")
        await act("send")
        await act("allow")
        XCTAssertEqual(focus.state["turns"]?.arrayValue?.count, 2)
        // Asked once.
        await act("type", ["text": "And warmer"])
        await act("send")
        XCTAssertNil(focus.state["overlay"])
        XCTAssertEqual(focus.state["turns"]?.arrayValue?.count, 3)
    }

    func testCreditsAreVerifiedAndBought() async throws {
        await begin(credit: 0, verified: false)
        await add(["Lake.dng"])
        XCTAssertEqual(focus.state["canUse"], false)
        XCTAssertFalse(offers("send"))
        await act("openCredits")
        XCTAssertEqual(focus.name, "credits")
        await act("verify")
        XCTAssertEqual(focus.state["verified"], true)
        XCTAssertEqual(focus.state["balance"], 0)
        await act("buy", ["pack": .string(CreditPack.ids[0])])
        XCTAssertEqual(focus.state["balance"], 2.5)
        XCTAssertEqual(fixtures.purchases.finishedPurchases, [CreditPack.ids[0]])

        // A purchase waiting for someone's approval arrives once approved.
        fixtures.purchases.nextPurchase(.askToBuy)
        await act("buy", ["pack": .string(CreditPack.ids[1])])
        XCTAssertEqual(focus.state["waitingForApproval"], true)
        fixtures.purchases.approveWaiting()
        _ = await driver.wait { _ in self.app.account.balance == 7.5 }
        XCTAssertEqual(app.account.balance, 7.5)

        await act("done")
        XCTAssertEqual(focus.name, "conversation")
        XCTAssertEqual(focus.state["canUse"], true)
    }

    func testPromptsAreChangedAndSent() async throws {
        await begin()
        await add(["Lake.dng"])
        await act("openPrompts")
        XCTAssertEqual(focus.name, "prompts")
        let first = try XCTUnwrap(app.prompts.prompts.first)
        await act("delete", ["id": .string(first.id.uuidString)])
        await act("add", ["title": "Moody", "text": "Darker and moodier."])
        await act("done")
        XCTAssertEqual(app.prompts.prompts.count, 4)
        XCTAssertEqual(app.prompts.prompts.last?.name, "Moody")
        await act("sendPrompt", ["id": .string(app.prompts.prompts.last!.id.uuidString)])
        XCTAssertEqual(focus.state["turns"]?[1]?["text"], "Darker and moodier.")
    }

    func testPhotosAreSharedSavedAndDeleted() async throws {
        await begin()
        let ids = await add(["One.dng", "Two.jpg", "Three.dng"])
        XCTAssertEqual(state("home", "photos")?.arrayValue?.count, 3)
        await act("select", ["ids": []])
        await act("selectAll")
        XCTAssertEqual(state("home", "selection")?.arrayValue?.count, 3)

        await act("share", ["ids": .array(ids.map { .string($0) }), "original": false])
        XCTAssertEqual(focus.name, "request")
        XCTAssertEqual(focus.state["files"], ["Three.jpg", "Two.jpg", "One.jpg"])
        await act("done")
        XCTAssertEqual(fixtures.engine.exports.count, 3)

        await act("share", ["ids": [.string(ids[0])], "original": true])
        XCTAssertEqual(focus.state["files"], ["Three.dng"])
        await act("done")

        await act("save", ["ids": .array(ids.prefix(2).map { .string($0) })])
        XCTAssertEqual(fixtures.photoLibrary.added, ["Three.jpg", "Two.jpg"])
        XCTAssertEqual(state("home", "saved"), 1)
        fixtures.photoLibrary.setAllowed(false)
        await act("save", ["ids": [.string(ids[0])]])
        XCTAssertEqual(state("home", "exportProblem"), "saveDenied")
        await act("dismissProblem")

        await act("delete", ["ids": [.string(ids[1])]])
        XCTAssertEqual(focus.actions.map(\.name), ["confirmDelete", "cancelDelete"])
        await act("cancelDelete")
        XCTAssertEqual(app.library.photos.count, 3)
        await act("delete", ["ids": [.string(ids[1])]])
        await act("confirmDelete")
        XCTAssertEqual(app.library.photos.map(\.id), [ids[0], ids[2]])
        await act("endSelecting")
        XCTAssertNil(state("home", "selection"))
    }

    /// The question before deleting comes out of where it was asked: the photo pressed (wherever it
    /// is in the grid), or the bar of chosen photos; never from somewhere else on screen.
    func testTheDeleteQuestionComesFromWhereItWasAsked() async {
        await begin()
        let ids = await add(["One.dng", "Two.jpg", "Three.dng"])
        let bottom = ids[2]

        await act("delete", ["ids": [.string(bottom)], "from": .string(bottom)])
        XCTAssertEqual(state("home", "deleting"), [.string(bottom)])
        XCTAssertEqual(state("home", "deletingFrom"), .string(bottom))
        XCTAssertEqual(focus.actions.map(\.name), ["confirmDelete", "cancelDelete"])
        await act("cancelDelete")
        XCTAssertNil(state("home", "deleting"))
        XCTAssertNil(state("home", "deletingFrom"))
        XCTAssertEqual(app.library.photos.count, 3)

        await act("delete", ["ids": [.string(bottom)], "from": .string(bottom)])
        await act("confirmDelete")
        XCTAssertEqual(app.library.photos.map(\.id), [ids[0], ids[1]])
        XCTAssertNil(state("home", "deletingFrom"))

        // Chosen photos: pressed, the question comes out of the photo pressed; from the bar, out of the bar.
        await act("select", ["ids": [.string(ids[0]), .string(ids[1])]])
        await act("delete", ["ids": [.string(ids[0]), .string(ids[1])], "from": .string(ids[1])])
        XCTAssertEqual(state("home", "deletingFrom"), .string(ids[1]))
        await act("cancelDelete")
        await act("delete", ["ids": [.string(ids[0]), .string(ids[1])]])
        XCTAssertEqual(state("home", "deleting")?.arrayValue?.count, 2)
        XCTAssertNil(state("home", "deletingFrom"))
        await act("confirmDelete")
        XCTAssertEqual(app.library.photos.count, 0)
        XCTAssertNil(state("home", "selection"))
    }

    func testAFileThatIsNotAPhotoIsSaidToBe() async {
        await begin()
        await add(["Notes.unreadable.txt", "Fine.jpg"])
        XCTAssertEqual(app.library.photos.map(\.name), ["Fine.jpg"])
        XCTAssertNotNil(state("home", "problem"))
        await act("dismissProblem")
        XCTAssertNil(state("home", "problem"))
    }

    func testAPhotoFromThePhotoLibraryIsNamedForWhenItWasTaken() async {
        await begin()
        await act("addFromPhotos")
        XCTAssertEqual(focus.state["kind"], "photos")
        await act("pick", ["paths": [.string(fixtures.sample("IMG_RANDOM.dng"))]])
        XCTAssertEqual(focus.name, "conversation")
        XCTAssertNotEqual(app.library.photos.first?.name, "IMG_RANDOM.dng")
    }

    func testAPickerClosedAddsNothing() async {
        await begin()
        await act("addFromFiles")
        await act("cancel")
        XCTAssertEqual(focus.name, "home")
        XCTAssertEqual(app.library.photos.count, 0)
    }

    func testDeletingAnOpenPhotoClosesIt() async {
        await begin()
        let ids = await add(["Lake.dng"])
        XCTAssertEqual(app.path.count, 1)
        app.delete(ids)
        await settle()
        XCTAssertEqual(focus.name, "home")
        XCTAssertEqual(app.engine.inUse, 0)
        XCTAssertEqual(fixtures.engine.openIDs, [], "nothing kept of a deleted photo")
    }
}

/// Settings and the camera.
@MainActor
final class SettingsAndCameraJourneys: Journey {
    func testSettings() async throws {
        await begin()
        await add(["Lake.dng"])
        await act("type", ["text": "Make it cinematic"])
        await act("send")
        await act("back")
        await act("openSettings")
        XCTAssertEqual(focus.name, "settings")
        XCTAssertEqual(focus.state["balance"], 2.47)
        XCTAssertGreaterThan(focus.state["spentInTotal"]?.doubleValue ?? 0, 0)
        await act("setFrames", ["on": true])
        XCTAssertTrue(fixtures.store.bool(forKey: Camera.framesKey))
        XCTAssertFalse(offers("discardFrames"), "no frames kept")

        await act("exportConversations")
        XCTAssertEqual(focus.name, "request")
        let files = try XCTUnwrap(focus.state["files"]?.arrayValue)
        XCTAssertEqual(files.count, 1)
        XCTAssertTrue(files[0].stringValue?.hasPrefix("Oscuru conversations") ?? false)
        await act("done")

        await act("openCredits")
        XCTAssertEqual(focus.name, "credits")
        await act("done")
        XCTAssertEqual(focus.name, "settings")
        await act("done")
        XCTAssertEqual(focus.name, "home")
    }

    func testTheCameraShootsAndThePhotoOpens() async throws {
        await begin()
        await act("openCamera")
        XCTAssertEqual(focus.name, "camera")
        _ = await driver.wait { $0.chain.last?.state["status"] == "ready" }
        await act("set", ["value": "iso", "amount": 400])
        XCTAssertTrue(focus.state["set"]?.arrayValue?.contains("iso") ?? false)
        await act("shoot")
        XCTAssertEqual(focus.state["shots"], 1)
        XCTAssertNotNil(focus.state["lastPhoto"])
        XCTAssertEqual(fixtures.cameras.first?.captured, 1)
        await act("openLastShot")
        XCTAssertEqual(focus.name, "conversation", "the photo taken last opens")
        XCTAssertEqual(app.library.photos.first?.info.isRaw, true)
        XCTAssertEqual(fixtures.cameras.first?.running, false)
        XCTAssertEqual(fixtures.engine.opened, 1, "the shot is read once: added and opened from what was read")

        // Closed without tapping the last shot, Home is back.
        await act("back")
        await act("openCamera")
        await act("closeCamera")
        XCTAssertEqual(focus.name, "home")
    }
}
