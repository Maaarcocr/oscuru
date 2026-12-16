import Foundation
import OscuruCore
import OscuruFixtures
import XCTest

@testable import OscuruFlow

/// A person's way through the app, on fixtures, by the screens' actions only: what the iPhone
/// app's UI tests do, without a phone. Each journey starts from an empty library.
@MainActor
class Journey: XCTestCase {
    var fixtures: Fixtures!
    var app: AppModel!
    var driver: Driver!

    /// How the journey starts: the person's credit, whether the App Store knows them, whether they
    /// let the assistant see their photos, and how slowly the model answers.
    func begin(credit: Double = 2.47, verified: Bool = true, consented: Bool = true, modelDelay: Double = 0.02) async {
        fixtures = Fixtures(credit: credit, verified: verified, consented: consented)
        app = AppModel(services: fixtures.services(model: ScriptedModel(delay: modelDelay)))
        driver = Driver(app: app)
        await app.start()
        await settle()
    }

    override func tearDown() async throws {
        if let fixtures {
            let unexpected = await fixtures.server.unexpected
            XCTAssertEqual(unexpected, [], "requests the fixtures do not answer")
            try? FileManager.default.removeItem(at: fixtures.root)
        }
        fixtures = nil
        app = nil
        driver = nil
    }

    // MARK: Doing

    /// Sends an action, as `do` on the command line, and lets what it started settle.
    func act(_ name: String, _ arguments: JSONValue = .null, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await driver.perform(name, arguments)
        } catch {
            XCTFail("\(name): \(error)\nfocus: \(focus.name) \(focus.actions.map(\.signature))", file: file, line: line)
        }
        await settle(file: file, line: line)
    }

    /// Whether an action is taken anywhere in the tree now.
    func offers(_ name: String) -> Bool { driver.tree.chain.contains { $0.actions.contains { $0.name == name } } }

    func settle(file: StaticString = #filePath, line: UInt = #line) async {
        let settled = await driver.settle(timeout: 30)
        XCTAssertTrue(settled, "still busy: \(driver.tree.chain.map(\.name))", file: file, line: line)
    }

    /// Adds files to the library as the file browser would, and returns their ids, newest first.
    @discardableResult
    func add(_ names: [String], file: StaticString = #filePath, line: UInt = #line) async -> [String] {
        await act("addFromFiles", file: file, line: line)
        XCTAssertEqual(focus.name, "request", file: file, line: line)
        await act("pick", ["paths": .array(names.map { .string(fixtures.sample($0)) })], file: file, line: line)
        return app.library.photos.map(\.id)
    }

    // MARK: Looking

    var focus: Node { driver.focus }

    /// The screen named `name` in the tree.
    func screen(_ name: String) -> Node? { driver.tree.chain.first { $0.name == name } }

    func state(_ screen: String, _ key: String) -> JSONValue? { self.screen(screen)?.state[key] }

    var conversation: EditorScreen? {
        if case .newStyle(let style)? = app.sheet { return style.conversation }
        return app.path.last?.conversation
    }
}

extension JSONValue {
    /// The element at `index` of an array.
    subscript(index: Int) -> JSONValue? {
        guard let array = arrayValue, array.indices.contains(index) else { return nil }
        return array[index]
    }
}
