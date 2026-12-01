import XCTest

/// What the UI tests share: finding things by accessibility identifier (never by text, so a test
/// runs in every language), waiting, going back, and keeping screenshots.
extension XCTestCase {
    func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }

    /// Goes back from a photo to the library. The system's back button is found by its own name,
    /// wherever a device puts it (a folding iPhone keeps it in a rail beside the screen, not in the bar).
    func back(_ app: XCUIApplication) {
        let named = app.buttons["BackButton"].firstMatch
        if named.waitForExistence(timeout: 5) {
            named.tap()
        } else {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
    }

    func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Whether something on screen says `text` in its label (a button's label holds all its words).
    func showing(_ app: XCUIApplication, _ text: String) -> Bool {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists
    }

    @MainActor
    func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
