import XCTest

/// The app against sample photos and a played-back model (-ui-testing). Elements are found by
/// accessibility identifier, never by text, so the same tests run in English and Italian.
/// What the app does is tested on Linux, by the journeys in OscuruFlowTests; these keep only what
/// needs the phone's own screens: the app starts and its screens are wired to the flow (opening a
/// preset), and touch on the library's grid (choosing photos with a finger).
/// Screenshots are kept in the result bundle and exported by CI, which is how the app is reviewed
/// without a Mac.
final class OscuruUITests: XCTestCase {
    /// Choosing photos on Home, with nine in the library: a press shows the system's menu for a
    /// photo, and neither opens it nor starts choosing; after Select, running a finger across a row
    /// chooses what it passes, going on down chooses everything in between in reading order, and a
    /// run that starts on a chosen photo lets go of what it passes.
    @MainActor
    func testChoosingSeveralPhotos() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing", "-ui-testing-photos", "9"]
        app.launch()
        let photos = app.descendants(matching: .any).matching(identifier: "library.photo")
        XCTAssertTrue(waitUntil(timeout: 120) { photos.count >= 9 }, "nine photos in the library")
        sleep(1)

        // A press: the system's menu, with the photo large above it.
        let first = photos.element(boundBy: 0)
        first.press(forDuration: 1.5)
        sleep(1)
        capture("09a-press-menu")
        XCTAssertFalse(element(app, "library.endSelect").exists, "a press does not start choosing")
        XCTAssertFalse(element(app, "composer.field").exists, "nor open the photo")
        let choose = element(app, "photo.menu.select")
        if choose.waitForExistence(timeout: 5) {
            choose.tap()
            XCTAssertTrue(element(app, "library.endSelect").waitForExistence(timeout: 10), "Select in the menu starts choosing")
            XCTAssertTrue(waitUntil(timeout: 10) { first.isSelected }, "with the photo pressed")
            element(app, "library.endSelect").tap()
        } else {
            // Its items are not found by identifier on every system: the screenshot shows the menu.
            add(XCTAttachment(string: "The menu's Select was not found by its identifier."))
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.12)).tap()
        }
        XCTAssertTrue(element(app, "library.select").waitForExistence(timeout: 10))

        // Choosing by running a finger across the photos.
        element(app, "library.select").tap()
        XCTAssertTrue(element(app, "library.endSelect").waitForExistence(timeout: 10))
        func chosen() -> Int { photos.allElementsBoundByIndex.filter(\.isSelected).count }
        func run(from start: Int, to end: Int) {
            let from = photos.element(boundBy: start).coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
            let to = photos.element(boundBy: end).coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        run(from: 0, to: 2)
        XCTAssertTrue(waitUntil(timeout: 10) { chosen() == 3 }, "a run across a row chooses the three it passes (chose \(chosen()))")
        capture("09b-finger-run")
        run(from: 3, to: 8)
        XCTAssertTrue(waitUntil(timeout: 10) { chosen() == 9 }, "a run on down the rows chooses everything in between (chose \(chosen()))")
        XCTAssertTrue(waitUntil(timeout: 5) { ((element(app, "library.chosenCount").label)).contains("9") }, "and says how many")
        run(from: 0, to: 1)
        XCTAssertTrue(waitUntil(timeout: 10) { chosen() == 7 }, "a run from a chosen photo lets go of what it passes (chose \(chosen()))")
        capture("09c-finger-run-back")
    }

    /// A Lightroom preset opened in the app (as from Files) becomes a style at once: the
    /// conversation that makes styles opens with it on a copy of a photo, and Home has it.
    @MainActor
    func testOpeningALightroomPreset() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing", "-ui-testing-preset"]
        app.launch()
        let done = element(app, "style.done")
        XCTAssertTrue(done.waitForExistence(timeout: 120), "the preset opens the conversation that makes styles")
        XCTAssertTrue(element(app, "composer.field").waitForExistence(timeout: 60), "ready to refine it")
        sleep(2)
        capture("10a-preset-imported")
        done.tap()
        let styles = app.descendants(matching: .any).matching(identifier: "library.style")
        XCTAssertTrue(waitUntil(timeout: 30) { styles.count >= 1 }, "the preset is saved as a style")
        capture("10b-preset-style")

        // Try the imported style on a photo. The strip should leave the photo in reach.
        element(app, "library.photo").tap()
        XCTAssertTrue(element(app, "thread.original").waitForExistence(timeout: 30))
        let toggle = element(app, "composer.styles")
        toggle.tap()
        let preview = element(app, "styles.item")
        XCTAssertTrue(preview.waitForExistence(timeout: 30))
        capture("10c-styles-in-photo")
        let gap = toggle.frame.minY - preview.frame.maxY
        XCTAssertGreaterThanOrEqual(gap, 0)
        XCTAssertLessThan(gap, toggle.frame.height, "Styles should sit directly above the composer")

        // Tap the sample landscape in the upper third of the screen. Targeting the element
        // itself would let XCTest scroll it into view even if the strip covered it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.0 / 3)).tap()
        XCTAssertTrue(element(app, "viewer.close").waitForExistence(timeout: 15), "the photo remains in reach")
    }
}
