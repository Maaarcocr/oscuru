import XCTest

/// The main flow, against a sample photo and a played-back model (-ui-testing): ask for an edit,
/// watch the assistant work and reply, open a version, save a filter, take a photo. Elements are
/// found by accessibility identifier, never by text, so the same test runs in English and Italian.
/// Screenshots are kept in the result bundle and exported by CI, which is how the app is reviewed
/// without a Mac.
final class OscuruUITests: XCTestCase {
    @MainActor
    func testEditingAPhotoWithTheAssistant() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing"]
        app.launch()

        // The library, with the sample photo.
        let photo = element(app, "library.photo")
        XCTAssertTrue(photo.waitForExistence(timeout: 60))
        capture("01-library")
        photo.tap()

        // The thread: the original, and a place to say what you want.
        let field = element(app, "composer.field")
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        XCTAssertTrue(element(app, "thread.original").waitForExistence(timeout: 30))
        capture("02-photo")

        // The prompts above the composer are the person's own: here one is added to them, with a
        // title for its button.
        element(app, "prompts.edit").tap()
        let add = element(app, "prompts.add")
        XCTAssertTrue(add.waitForExistence(timeout: 10), "the prompts can be changed")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "prompts.row").count, 4, "the app starts with four")
        add.tap()
        let title = element(app, "prompts.title")
        XCTAssertTrue(title.waitForExistence(timeout: 10), "a new prompt opens to be written")
        title.tap()
        app.typeText("Film")
        element(app, "prompts.text").tap()
        app.typeText("Warm film look")
        capture("02b-prompts")
        back(app)
        let done = element(app, "prompts.done")
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        done.tap()
        XCTAssertTrue(app.buttons["Film"].waitForExistence(timeout: 10), "and is above the composer with the others, under its title")

        // An instruction. The assistant works, the photo changes, then it replies in the thread.
        field.tap()
        field.typeText("Make it cinematic and recover the sky")
        capture("03-typing")
        element(app, "composer.send").tap()
        // Before anything goes to the AI model the person is asked, once; the instruction waits for the answer.
        let allow = element(app, "consent.allow")
        XCTAssertTrue(allow.waitForExistence(timeout: 15), "asked before the photo goes to the AI model")
        capture("03b-consent")
        allow.tap()
        XCTAssertTrue(element(app, "composer.stop").waitForExistence(timeout: 30))
        capture("04-working")
        // Words sent while it works join its work between two steps.
        field.tap()
        field.typeText("Keep the sky blue")
        element(app, "composer.send").tap()
        capture("04b-sent-while-working")
        XCTAssertTrue(element(app, "thread.reply").waitForExistence(timeout: 120), "the assistant replies")
        // Done: the words may have joined the run or started a second one, so wait until nothing is working.
        func idle() -> Bool { !element(app, "composer.stop").exists && !element(app, "thread.working").exists }
        XCTAssertTrue(waitUntil(timeout: 180) { idle() && { sleep(2); return idle() }() }, "and is done")
        capture("05-reply")
        element(app, "thread.steps").tap()
        XCTAssertTrue(element(app, "steps.done").waitForExistence(timeout: 30))
        sleep(1)
        capture("06-steps")
        element(app, "steps.done").tap()

        // A version full screen.
        element(app, "thread.version").tap()
        XCTAssertTrue(element(app, "viewer.close").waitForExistence(timeout: 30))
        capture("07-viewer")
        element(app, "viewer.close").tap()

        // Styles, beside the composer: save this look as one, and see it tried on the photo.
        element(app, "composer.styles").tap()
        XCTAssertTrue(element(app, "styles.save").waitForExistence(timeout: 30))
        element(app, "styles.save").tap()
        let naming = app.alerts.firstMatch
        XCTAssertTrue(naming.waitForExistence(timeout: 30))
        let name = naming.textFields.firstMatch
        name.tap()
        name.typeText("Dusk")
        for label in ["Save", "Salva"] where naming.buttons[label].exists {
            naming.buttons[label].tap()
            break
        }
        XCTAssertTrue(element(app, "styles.item").waitForExistence(timeout: 30), "the style is saved")
        sleep(1)
        capture("08-styles")
        element(app, "composer.styles").tap()

        // Home: the style is there, with the way to make one from pictures.
        back(app)
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        XCTAssertTrue(element(app, "library.style").waitForExistence(timeout: 30))
        capture("09-library")
        // A new style, from words here (pictures come from the system's picker): the assistant makes it
        // on a copy of one of the photos, names it and saves it, and it joins the others on Home.
        element(app, "library.newStyle").tap()
        let words = element(app, "style.words")
        XCTAssertTrue(words.waitForExistence(timeout: 30))
        sleep(1)
        capture("09-new-style")
        words.tap()
        words.typeText("Warm golden light, soft contrast")
        element(app, "style.make").tap()
        XCTAssertTrue(element(app, "style.canvas").waitForExistence(timeout: 30), "the style is being made")
        capture("09a-style-making")
        XCTAssertTrue(element(app, "style.reply").waitForExistence(timeout: 90), "the assistant says what it made")
        sleep(2)
        capture("09b-style-made")
        element(app, "style.done").tap()
        XCTAssertTrue(
            waitUntil(timeout: 30) { app.descendants(matching: .any).matching(identifier: "library.style").count >= 2 }, "the new style is on Home")

        // A style goes on photos by tapping it, then them.
        element(app, "library.style").tap()
        XCTAssertTrue(element(app, "library.applyStyle").waitForExistence(timeout: 30))
        photo.tap()
        capture("09-style-photos")
        element(app, "library.applyStyle").tap()
        XCTAssertTrue(element(app, "library.select").waitForExistence(timeout: 60), "applied, and back to the library")

        // Selecting, as in Photos: Select, then tap photos (or run a finger across them: below).
        element(app, "library.select").tap()
        XCTAssertTrue(element(app, "library.endSelect").waitForExistence(timeout: 30), "Select starts choosing")
        photo.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { photo.isSelected }, "a tap chooses a photo")
        XCTAssertFalse(element(app, "composer.field").exists, "and does not open it")
        XCTAssertTrue(element(app, "library.selectDay").exists, "a whole day can be chosen from its header")
        capture("09-select")

        element(app, "library.endSelect").tap()
        XCTAssertTrue(element(app, "library.camera").waitForExistence(timeout: 30))
        element(app, "library.camera").tap()
        let shutter = element(app, "camera.shutter")
        XCTAssertTrue(shutter.waitForExistence(timeout: 30))
        sleep(1)
        capture("10-camera")
        // The exposure is a line of values, the camera's until one is tapped and turned on its dial.
        let time = element(app, "camera.value.time")
        XCTAssertTrue(time.waitForExistence(timeout: 10))
        let automatic = time.value as? String
        time.tap()
        let dial = element(app, "camera.dial")
        XCTAssertTrue(dial.waitForExistence(timeout: 10), "a value opens its dial")
        dial.swipeLeft()
        XCTAssertTrue(waitUntil(timeout: 10) { (time.value as? String) != automatic }, "turning the dial sets the time by hand")
        capture("10a-camera-time")
        XCTAssertTrue(element(app, "camera.histogram").exists, "the live picture's histogram is on screen")
        // Tapped again, the value puts its dial away, and the lenses are back in its place.
        time.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { !dial.exists }, "a value's dial closes when it is tapped again")
        // Two ways to shoot; ProRAW zooms anywhere between the lenses, and the shot is framed that way.
        element(app, "camera.mode.proRAW").tap()
        XCTAssertTrue(element(app, "camera.lenses").waitForExistence(timeout: 10))
        element(app, "camera.viewfinder").pinch(withScale: 2.5, velocity: 1)
        sleep(1)
        capture("10b-camera-proraw")
        // The zoom buttons open into a dial that turns under the finger.
        element(app, "camera.lenses").press(forDuration: 0.1, thenDragTo: element(app, "camera.viewfinder"))
        capture("10c-camera-dial")
        // The thirds grid (and, on a phone, the level) over the viewfinder.
        element(app, "camera.guides").tap()
        capture("10d-camera-grid")
        shutter.tap()
        let lastShot = element(app, "camera.lastShot")
        XCTAssertTrue(waitUntil(timeout: 60) { lastShot.exists && lastShot.isEnabled }, "the shot lands in the library")
        sleep(1)
        capture("11-camera-shot")
        lastShot.tap()
        XCTAssertTrue(element(app, "thread.original").waitForExistence(timeout: 30), "the shot opens as a new conversation")
        sleep(2)
        capture("12-camera-photo")

        // Settings.
        back(app)
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        element(app, "library.settings").tap()
        // Credits: the balance the server keeps for this Apple ID, a hundred credits to the dollar.
        let credits = element(app, "settings.credits")
        XCTAssertTrue(credits.waitForExistence(timeout: 30))
        XCTAssertTrue(
            waitUntil(timeout: 10) { credits.label.contains("247") || ((credits.value as? String) ?? "").contains("247") || showing(app, "247") },
            "the balance shows as credits")
        capture("13-settings")
        // The packs are a screen of their own: the balance, large, and a tile for each pack, priced by the
        // App Store (its sandbox, here), or a note when it cannot say.
        credits.tap()
        let balance = element(app, "credits.balance")
        XCTAssertTrue(balance.waitForExistence(timeout: 30))
        XCTAssertTrue(waitUntil(timeout: 10) { balance.label.contains("247") || showing(app, "247") }, "with the balance")
        _ = waitUntil(timeout: 30) { element(app, "credits.pack.250").exists || element(app, "credits.unavailable").exists }
        sleep(1)
        capture("13b-credits")
        back(app)
        XCTAssertTrue(credits.waitForExistence(timeout: 30), "back to Settings")

        // Frames, a feature of the camera, is turned on here (it may be on already, from an earlier run).
        // It is below the credits, further down the page than a screen may show.
        let frames = app.switches["settings.frames"]
        for _ in 0..<4 where !frames.exists { app.swipeUp() }
        XCTAssertTrue(frames.waitForExistence(timeout: 10))
        if (frames.value as? String) != "1" { frames.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap() }
        XCTAssertTrue(waitUntil(timeout: 10) { (frames.value as? String) == "1" }, "frames can be turned on")

        // Share, last, in a fresh launch: it ends in the system's share sheet.
        app.terminate()
        app.launch()
        XCTAssertTrue(photo.waitForExistence(timeout: 60))
        // With frames turned on, the camera has one more value in its line, in zero processing
        // (the camera opens as it was left, which was in ProRAW).
        element(app, "library.camera").tap()
        XCTAssertTrue(element(app, "camera.mode.zero").waitForExistence(timeout: 30))
        element(app, "camera.mode.zero").tap()
        XCTAssertTrue(element(app, "camera.value.frames").waitForExistence(timeout: 30), "the camera offers frames")
        element(app, "camera.value.frames").tap()
        XCTAssertTrue(element(app, "camera.dial").waitForExistence(timeout: 10))
        element(app, "camera.dial").swipeLeft()
        // With more than one frame, the two choices that go with them are beside the dial.
        let bracket = element(app, "camera.bracket")
        XCTAssertTrue(bracket.waitForExistence(timeout: 10), "more than one frame can be bracketed")
        bracket.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { (bracket.value as? String) == "±1" }, "a tap goes to the next bracket")
        XCTAssertTrue(element(app, "camera.interval").exists, "and spaced apart")
        capture("16-camera-frames")
        element(app, "camera.close").tap()
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        photo.tap()
        let share = element(app, "share")
        XCTAssertTrue(share.waitForExistence(timeout: 30))
        // Saving to Photos is its own button beside Share. (Not tapped: the system would ask for access.)
        XCTAssertTrue(element(app, "save").exists, "a photo can be saved to Photos in one tap")
        share.tap()
        let developed = element(app, "share.developed")
        XCTAssertTrue(developed.waitForExistence(timeout: 30))
        capture("16-share")
        developed.tap()
        _ = app.otherElements["ActivityListView"].waitForExistence(timeout: 30)
        capture("17-share-sheet")
        XCTAssertFalse(app.alerts.firstMatch.exists, "the photo was developed for sharing")
    }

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

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }

    /// Goes back from a photo to the library. The system's back button is found by its own name,
    /// wherever a device puts it (a folding iPhone keeps it in a rail beside the screen, not in the bar).
    private func back(_ app: XCUIApplication) {
        let named = app.buttons["BackButton"].firstMatch
        if named.waitForExistence(timeout: 5) {
            named.tap()
        } else {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
    }

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Whether something on screen says `text` in its label (a button's label holds all its words).
    private func showing(_ app: XCUIApplication, _ text: String) -> Bool {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists
    }

    @MainActor
    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
