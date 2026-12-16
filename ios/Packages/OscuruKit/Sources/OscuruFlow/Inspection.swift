import Foundation
import OscuruCore

/// A screen as the command line, the tests and the iPhone app's debug socket see it: its name,
/// its state as JSON, the actions it takes now, and the screen in front of it, if any. The deepest
/// one is the screen in focus; an action goes to the deepest screen that takes it, so a container
/// (the app, a photo) lends actions such as `back` to whatever is in front of it.
public struct Node: Encodable, Sendable {
    public var name: String
    public var state: JSONValue
    public var actions: [ActionInfo]
    /// The screen in front of this one.
    public var child: Node? {
        get { next.first }
        set { next = newValue.map { [$0] } ?? [] }
    }
    private var next: [Node] = []

    public init(name: String, state: JSONValue, actions: [ActionInfo], child: Node? = nil) {
        self.name = name
        self.state = state
        self.actions = actions
        self.child = child
    }

    private enum CodingKeys: String, CodingKey { case name, state, actions, child }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(state, forKey: .state)
        try container.encode(actions.map(\.signature), forKey: .actions)
        try container.encodeIfPresent(child, forKey: .child)
    }

    /// The screens from the root to the one in focus.
    public var chain: [Node] { [self] + (child?.chain ?? []) }
}

/// An action a screen takes, and what it needs: argument names and what each is.
public struct ActionInfo: Encodable, Sendable, Equatable {
    public var name: String
    public var arguments: [String: String]

    /// How it is written: `open(id: photo id)`.
    public var signature: String {
        arguments.isEmpty ? name : "\(name)(\(arguments.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")))"
    }

    public init(_ name: String, _ arguments: [String: String] = [:]) {
        self.name = name
        self.arguments = arguments
    }
}

/// A screen of the application: state out, actions in.
@MainActor
public protocol Screen: AnyObject {
    associatedtype Action: Decodable & Sendable
    associatedtype State: Encodable

    /// Its name in the tree.
    var screenName: String { get }
    /// What it shows now.
    var state: State { get }
    /// The actions it takes now (an action not listed is refused).
    var actions: [ActionInfo] { get }
    /// The screen in front of it.
    var front: (any Screen)? { get }
    /// Does what an action says, returning once its own work is done (not the assistant's).
    func send(_ action: Action) async
}

public enum InspectionError: Error, CustomStringConvertible, Equatable {
    case unknownAction(String, available: [String])
    case badArguments(String, String)

    public var description: String {
        switch self {
        case .unknownAction(let name, let available):
            return "No screen in the tree takes \(name) now. Available: \(available.joined(separator: ", "))"
        case .badArguments(let name, let problem): return "Arguments for \(name): \(problem)"
        }
    }
}

extension Screen {
    public var front: (any Screen)? { nil }

    /// The screen and everything in front of it.
    public var node: Node {
        Node(name: screenName, state: JSONValue.encoding(state), actions: actions, child: front?.node)
    }

    /// Decodes `arguments` as the action named `name` (Swift's own enum coding: the case's labelled
    /// values as an object) and sends it.
    func perform(_ name: String, _ arguments: JSONValue) async throws {
        let wrapped = JSONValue.object([name: arguments == .null ? .object([:]) : arguments])
        let action: Action
        do {
            action = try JSONDecoder().decode(Action.self, from: Data(wrapped.text().utf8))
        } catch {
            throw InspectionError.badArguments(name, String(describing: error))
        }
        await send(action)
    }

    /// The screens from this one to the one in focus.
    var chain: [any Screen] {
        var screens: [any Screen] = [self]
        while let next = screens.last?.front { screens.append(next) }
        return screens
    }
}

extension JSONValue {
    /// Any encodable value as JSON (dates as ISO 8601).
    public static func encoding<T: Encodable>(_ value: T) -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value), let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .null }
        return decoded
    }
}

/// Drives the application as a person would, through its screens' actions only: what the command
/// line, the journeys and the debug socket all use.
@MainActor
public final class Driver {
    public let app: AppModel
    /// Actions sent and not yet done (one may wait for a picker's answer).
    private var running = 0

    public init(app: AppModel) {
        self.app = app
    }

    /// The whole tree, from the application to the screen in focus.
    public var tree: Node { app.tree }

    /// The screen in focus.
    public var focus: Node { tree.chain.last! }

    /// Sends the action named `name` to the deepest screen that takes it now.
    public func perform(_ name: String, _ arguments: JSONValue = .null) async throws {
        let screens = app.screens
        for screen in screens.reversed() where screen.actions.contains(where: { $0.name == name }) {
            // An action that asks the platform (a picker, the share sheet) waits for its answer,
            // which is the next action's to give: it returns once the question is asked.
            let asked = Set(app.requests.pending.map(\.id))
            let outcome = Outcome()
            running += 1
            Task {
                defer { self.running -= 1 }
                do {
                    try await screen.perform(name, arguments)
                    outcome.result = .success(())
                } catch {
                    outcome.result = .failure(error)
                }
            }
            while outcome.result == nil {
                if app.requests.pending.contains(where: { !asked.contains($0.id) }) { return }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            return try outcome.result!.get()
        }
        throw InspectionError.unknownAction(name, available: screens.flatMap { $0.actions.map(\.name) })
    }

    /// Waits until `condition` holds of the tree, letting the application's work run meanwhile.
    /// False if it has not after `timeout` seconds.
    @discardableResult
    public func wait(timeout: Double = 30, until condition: (Node) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition(tree) { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition(tree)
    }

    /// Waits until the screen named `name` is in focus.
    @discardableResult
    public func wait(for name: String, timeout: Double = 30) async -> Bool {
        await wait(timeout: timeout) { $0.chain.last?.name == name }
    }

    /// Waits until nothing is busy: no photo opening, the assistant idle, no export under way.
    @discardableResult
    public func settle(timeout: Double = 60) async -> Bool {
        // Quiet for a few looks in a row: one piece of work can hand over to the next.
        var quiet = 0
        return await wait(timeout: timeout) { tree in
            // Waiting for the platform's answer (a picker) is waiting for the person: settled.
            let idle = !app.requests.pending.isEmpty || (running == 0 && !tree.chain.contains { $0.state["busy"]?.boolValue == true })
            quiet = idle ? quiet + 1 : 0
            return quiet >= 3
        }
    }
}

@MainActor
private final class Outcome {
    var result: Result<Void, Error>?
}

/// The JSON protocol of the command line and the debug socket, one request per line:
/// `{"ls": {}}`, `{"do": {"action": "open", "arguments": {...}}}`, `{"wait": {"screen": "...", "timeout": 10}}`,
/// `{"settle": {}}`. Every answer is one line: `{"ok": true, "tree": ...}` or `{"ok": false, "error": "..."}`.
@MainActor
public struct DriverProtocol {
    public let driver: Driver

    public init(driver: Driver) {
        self.driver = driver
    }

    public func answer(_ line: String) async -> String {
        guard let request = JSONValue(text: line), case .object(let fields) = request, let (verb, body) = fields.first else {
            return reply(error: "Not a request: \(line)")
        }
        switch verb {
        case "ls":
            return reply(tree: driver.tree)
        case "do":
            guard let name = body["action"]?.stringValue else { return reply(error: "do needs an action") }
            do {
                try await driver.perform(name, body["arguments"] ?? .null)
                return reply(tree: driver.tree)
            } catch {
                return reply(error: String(describing: error))
            }
        case "wait":
            let timeout = body["timeout"]?.doubleValue ?? 30
            let ok: Bool
            if let screen = body["screen"]?.stringValue {
                ok = await driver.wait(for: screen, timeout: timeout)
            } else {
                ok = await driver.settle(timeout: timeout)
            }
            return ok ? reply(tree: driver.tree) : reply(error: "Timed out", tree: driver.tree)
        case "settle":
            let ok = await driver.settle(timeout: body["timeout"]?.doubleValue ?? 60)
            return ok ? reply(tree: driver.tree) : reply(error: "Timed out", tree: driver.tree)
        default:
            return reply(error: "Unknown request \(verb)")
        }
    }

    private func reply(tree: Node) -> String {
        JSONValue.object(["ok": .bool(true), "tree": .encoding(tree)]).text()
    }

    private func reply(error: String, tree: Node? = nil) -> String {
        var fields: [String: JSONValue] = ["ok": .bool(false), "error": .string(error)]
        if let tree { fields["tree"] = .encoding(tree) }
        return JSONValue.object(fields).text()
    }
}
