import Foundation
import OscuruCore
import XCTest

@testable import OscuruFlow

/// The command line's and the debug socket's protocol: one JSON request per line, one answer per line.
@MainActor
final class ProtocolTests: Journey {
    func testRequestsAndAnswers() async throws {
        await begin()
        let channel = DriverProtocol(driver: driver)
        func ask(_ line: String) async throws -> JSONValue {
            let text = await channel.answer(line)
            return try XCTUnwrap(JSONValue(text: text))
        }

        let listed = try await ask(#"{"ls": {}}"#)
        XCTAssertEqual(listed["ok"], true)
        XCTAssertEqual(listed["tree"]?["name"], "app")
        XCTAssertEqual(listed["tree"]?["child"]?["name"], "home")
        XCTAssertTrue(listed["tree"]?["child"]?["actions"]?.arrayValue?.contains("open(id: photo id)") ?? false)

        let wrong = try await ask(#"{"do": {"action": "send"}}"#)
        XCTAssertEqual(wrong["ok"], false)
        XCTAssertTrue(wrong["error"]?.stringValue?.contains("No screen in the tree takes send") ?? false)

        let badArguments = try await ask(#"{"do": {"action": "open", "arguments": {"name": 1}}}"#)
        XCTAssertEqual(badArguments["ok"], false)

        let asked = try await ask(#"{"do": {"action": "addFromFiles"}}"#)
        XCTAssertEqual(asked["tree"]?["child"]?["child"]?["name"], "request", "a picker asked is in front, waiting for its answer")
        let path = fixtures.sample("Lake.dng")
        _ = await channel.answer(#"{"do": {"action": "pick", "arguments": {"paths": ["\#(path)"]}}}"#)
        let opened = try await ask(#"{"wait": {"screen": "conversation", "timeout": 10}}"#)
        XCTAssertEqual(opened["ok"], true)
        let settled = try await ask(#"{"settle": {}}"#)
        XCTAssertEqual(settled["tree"]?["child"]?["child"]?["state"]?["busy"], false)

        let nonsense = await channel.answer("nonsense")
        XCTAssertEqual(JSONValue(text: nonsense)?["ok"], false)
    }
}
