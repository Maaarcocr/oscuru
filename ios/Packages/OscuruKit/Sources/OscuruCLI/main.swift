import Foundation
import OscuruCore
import OscuruFixtures
import OscuruFlow

/// Oscuru without its screens: the application on fixtures, driven by its screens' actions.
///
///     oscuru-cli [--root DIR] [--json] ls
///     oscuru-cli [--root DIR] do ACTION ['{"argument": value}'] [-- do ACTION ... | -- wait [SCREEN] | -- ls]
///     oscuru-cli [--root DIR] serve        # one JSON request per line on stdin, one answer per line
///
/// Without --root the library lives in a new temporary folder; with it, photos, styles and
/// settings stay there between runs. Nothing reaches the network: Oscuru's server, the App Store,
/// the camera and the model are all fixtures.
@MainActor
enum CLI {
    static func run(_ arguments: [String]) async -> Int32 {
        var arguments = arguments
        var root: URL?
        var json = false
        while let first = arguments.first, first.hasPrefix("--") {
            arguments.removeFirst()
            switch first {
            case "--root":
                guard !arguments.isEmpty else { return usage() }
                root = URL(fileURLWithPath: arguments.removeFirst(), isDirectory: true)
            case "--json": json = true
            default: return usage()
            }
        }
        guard !arguments.isEmpty else { return usage() }
        let fixtures = Fixtures(root: root)
        let app = AppModel(services: fixtures.services())
        let driver = Driver(app: app)
        let channel = DriverProtocol(driver: driver)
        await app.start()
        await driver.settle(timeout: 10)

        if arguments == ["serve"] {
            while let line = readLine() {
                guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                print(await channel.answer(line))
                fflush(stdout)
            }
            return 0
        }

        // Commands separated by "--", run in order; the tree is printed after the last.
        let commands = arguments.split(separator: "--").map(Array.init)
        for command in commands {
            guard let verb = command.first else { continue }
            let request: JSONValue
            switch verb {
            case "ls": request = ["ls": [:]]
            case "do":
                guard command.count >= 2 else { return usage() }
                var body: [String: JSONValue] = ["action": .string(command[1])]
                if command.count >= 3 {
                    guard let parsed = JSONValue(text: command[2]) else {
                        FileHandle.standardError.write(Data("Not JSON: \(command[2])\n".utf8))
                        return 2
                    }
                    body["arguments"] = parsed
                }
                request = ["do": .object(body)]
            case "wait":
                request = command.count >= 2 ? ["wait": ["screen": .string(command[1])]] : ["settle": [:]]
            default: return usage()
            }
            let answer = JSONValue(text: await channel.answer(request.text())) ?? .null
            guard answer["ok"]?.boolValue == true else {
                FileHandle.standardError.write(Data("\(answer["error"]?.stringValue ?? "failed")\n".utf8))
                return 1
            }
            // Each action's own work is done; what it started (the assistant, an import) settles too.
            await driver.settle(timeout: 60)
        }
        print(json ? JSONValue.encoding(driver.tree).text(pretty: true) : describe(driver.tree))
        let unexpected = await fixtures.server.unexpected
        if !unexpected.isEmpty {
            FileHandle.standardError.write(Data("Requests no fixture answers: \(unexpected.joined(separator: ", "))\n".utf8))
            return 3
        }
        return 0
    }

    /// The tree as a person reads it: each screen, what it shows, and what it takes; the screen in focus last.
    static func describe(_ tree: Node) -> String {
        tree.chain.enumerated().map { depth, node in
            let indent = String(repeating: "  ", count: depth)
            var lines = ["\(indent)▸ \(node.name)"]
            if case .object(let fields) = node.state {
                for (key, value) in fields.sorted(by: { $0.key < $1.key }) where value != .null {
                    lines.append("\(indent)    \(key): \(value.text())")
                }
            }
            if !node.actions.isEmpty {
                lines.append("\(indent)    actions: \(node.actions.map(\.signature).joined(separator: " · "))")
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    static func usage() -> Int32 {
        FileHandle.standardError.write(
            Data(
                """
                usage: oscuru-cli [--root DIR] [--json] ls
                       oscuru-cli [--root DIR] [--json] do ACTION ['{"argument": value}'] [-- do ACTION ...] [-- wait [SCREEN]] [-- ls]
                       oscuru-cli [--root DIR] serve

                """.utf8))
        return 64
    }
}

let status = await CLI.run(Array(CommandLine.arguments.dropFirst()))
exit(status)
