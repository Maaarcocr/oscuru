import XCTest

/// The App Store's screenshots: what the app does, on real photos (Tests/Showcase) rather than the
/// drawn sample. scripts/app-store-screenshots.sh runs this on the largest iPhone, once per shipped
/// language, and sets OSCURU_SCREENSHOTS to that language; without it this is skipped. What the
/// person types is in that language, and the played-back model answers in it.
final class AppStoreScreenshots: XCTestCase {
    @MainActor
    func testScreenshots() throws {
        guard let language = ProcessInfo.processInfo.environment["OSCURU_SCREENSHOTS"] else {
            throw XCTSkip("Taken by scripts/app-store-screenshots.sh.")
        }
        func say(_ english: String, _ italiano: String) -> String { language == "it" ? italiano : english }
        continueAfterFailure = false
        let showcase = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Showcase")
        XCTAssertTrue(FileManager.default.fileExists(atPath: showcase.appending(path: "library").path), "the showcase's photos are at \(showcase.path)")
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing"]
        app.launchEnvironment["OSCURU_SHOWCASE"] = showcase.path
        app.launch()

        // Home, with the photos.
        let photos = app.descendants(matching: .any).matching(identifier: "library.photo")
        XCTAssertTrue(waitUntil(timeout: 180) { photos.count >= 12 }, "the showcase's photos are in the library (\(photos.count))")
        sleep(2)
        capture("01-home")

        // Asking for an edit in words, on the newest photo; the assistant works and answers.
        photos.element(boundBy: 0).tap()
        let field = element(app, "composer.field")
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        XCTAssertTrue(element(app, "thread.original").waitForExistence(timeout: 30))
        field.tap()
        field.typeText(say("Make it cinematic and bring back the sky", "Rendila cinematografica e recupera il cielo"))
        element(app, "composer.send").tap()
        let allow = element(app, "consent.allow")
        XCTAssertTrue(allow.waitForExistence(timeout: 15), "asked once before photos go to the AI model")
        allow.tap()
        XCTAssertTrue(element(app, "thread.reply").waitForExistence(timeout: 120), "the assistant replies")
        func idle() -> Bool { !element(app, "composer.stop").exists && !element(app, "thread.working").exists }
        XCTAssertTrue(waitUntil(timeout: 180) { idle() && { sleep(2); return idle() }() }, "and is done")
        sleep(1)
        capture("02-edit")

        // What it did, step by step.
        element(app, "thread.steps").tap()
        XCTAssertTrue(element(app, "steps.done").waitForExistence(timeout: 30))
        sleep(1)
        capture("03-steps")
        element(app, "steps.done").tap()

        // The new version, full screen.
        element(app, "thread.version").tap()
        XCTAssertTrue(element(app, "viewer.close").waitForExistence(timeout: 30))
        sleep(1)
        capture("04-version")
        element(app, "viewer.close").tap()

        // A style made from pictures with a look the person loves, and words.
        back(app)
        let newStyle = element(app, "library.newStyle")
        XCTAssertTrue(newStyle.waitForExistence(timeout: 30))
        newStyle.tap()
        let words = element(app, "style.words")
        XCTAssertTrue(words.waitForExistence(timeout: 30))
        XCTAssertTrue(
            waitUntil(timeout: 30) { app.descendants(matching: .any).matching(identifier: "style.picture").count >= 3 }, "the pictures are there to make it from")
        words.tap()
        words.typeText(say("Warm, low sun and soft contrast", "Sole basso e caldo, contrasto morbido"))
        // The keyboard goes, as a finger pulling the page down puts it away.
        app.scrollViews.firstMatch.swipeDown()
        sleep(1)
        capture("05-new-style")
        element(app, "style.make").tap()
        XCTAssertTrue(element(app, "style.canvas").waitForExistence(timeout: 30), "the style is being made")
        XCTAssertTrue(element(app, "style.reply").waitForExistence(timeout: 120), "the assistant says what it made")
        sleep(3)
        capture("06-style")
        element(app, "style.done").tap()

        // The style on several photos at once.
        let style = element(app, "library.style")
        XCTAssertTrue(style.waitForExistence(timeout: 30), "the style is on Home")
        style.tap()
        XCTAssertTrue(element(app, "library.applyStyle").waitForExistence(timeout: 30))
        for index in 1...4 { photos.element(boundBy: index).tap() }
        sleep(1)
        capture("07-apply-style")
        element(app, "library.applyStyle").tap()
        XCTAssertTrue(element(app, "library.select").waitForExistence(timeout: 60), "applied, and back to the library")
        sleep(3)
        capture("08-styled")

        // The camera, with a value on its dial.
        element(app, "library.camera").tap()
        XCTAssertTrue(element(app, "camera.shutter").waitForExistence(timeout: 30))
        sleep(2)
        capture("09-camera")
        let time = element(app, "camera.value.time")
        XCTAssertTrue(time.waitForExistence(timeout: 10))
        time.tap()
        let dial = element(app, "camera.dial")
        XCTAssertTrue(dial.waitForExistence(timeout: 10))
        dial.swipeRight()
        sleep(1)
        capture("10-camera-dial")
        element(app, "camera.close").tap()

        // Credits, bought once and kept.
        let settings = element(app, "library.settings")
        XCTAssertTrue(settings.waitForExistence(timeout: 30))
        settings.tap()
        let credits = element(app, "settings.credits")
        XCTAssertTrue(credits.waitForExistence(timeout: 30))
        credits.tap()
        XCTAssertTrue(element(app, "credits.balance").waitForExistence(timeout: 30))
        _ = waitUntil(timeout: 30) { element(app, "credits.pack.250").exists || element(app, "credits.unavailable").exists }
        sleep(1)
        capture("11-credits")
    }
}
