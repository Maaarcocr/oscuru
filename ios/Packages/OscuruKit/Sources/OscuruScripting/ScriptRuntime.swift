import CQuickJS
import Foundation
import OscuruCore

/// Scripts can spend a long time in JavaScript or waiting for the renderer. Keep that
/// work off Swift's cooperative pool, without detaching it from the caller's task.
private final class ScriptQueue: SerialExecutor {
    private let queue = DispatchQueue(label: "app.oscuru.script", qos: .userInitiated)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }
}

/// One REPL per photo. The actor never suspends with a script in progress.
public actor ScriptRuntime {
    private nonisolated let queue = ScriptQueue()
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private weak var host: ScriptHost?
    private var context: Context?
    nonisolated static let maxReturnLength = 20000

    public init(host: ScriptHost) {
        self.host = host
    }

    public func run(_ request: ScriptRequest) -> ScriptOutcome {
        let started = Date()
        var outcome = ScriptOutcome(error: nil, state: request.state, changes: [], logs: [], returnValue: nil, shown: [], durationMs: 0)
        guard let host else {
            outcome.error = ScriptFailure(name: "Error", message: "The photo is no longer open.")
            return outcome
        }
        let session = ScriptSession(request: request, host: host)
        let startedScript = !Task.isCancelled
        if startedScript {
            if context == nil { context = Context() }
            do throws(ScriptFailure) {
                guard let context else { throw ScriptFailure(name: "Error", message: "Could not start JavaScript.") }
                outcome.returnValue = try context.evaluate(session)
            } catch {
                outcome.error = error
            }
        }
        if Task.isCancelled {
            if startedScript { context = nil }
            outcome.error = ScriptFailure(name: "Cancelled", message: "The script was stopped.")
            outcome.returnValue = nil
        } else if outcome.error == nil {
            outcome.state = session.draft
            outcome.changes = session.draft.changes(from: request.state)
        }
        outcome.logs = session.logs
        outcome.shown = session.shown
        outcome.durationMs = Int(Date().timeIntervalSince(started) * 1000)
        return outcome
    }

    private final class Context {
        let rt: OpaquePointer
        let js: OpaquePointer

        init?() {
            guard let rt = JS_NewRuntime() else { return nil }
            self.rt = rt
            // Leave room on a dispatch worker's stack for the native photo calls. The
            // heap belongs to JS alone. Images and the renderer stay outside it.
            JS_SetMaxStackSize(rt, 256 * 1024)
            JS_SetMemoryLimit(rt, 64 * 1024 * 1024)
            JS_SetCanBlock(rt, false)
            JS_SetInterruptHandler(rt, { _, _ in Task.isCancelled ? 1 : 0 }, nil)
            guard let js = JS_NewContext(rt) else {
                JS_FreeRuntime(rt)
                return nil
            }
            self.js = js
            let setup = JS_Eval(js, prelude, prelude.utf8.count, "oscuru-prelude.js", JS_EVAL_TYPE_GLOBAL)
            defer { JS_FreeValue(js, setup) }
            guard !JS_IsException(setup) else { return nil }
            var native = JS_NewCFunction(js, callPhoto, "native", 2)
            defer { JS_FreeValue(js, native) }
            guard !JS_IsException(native) else { return nil }
            let installed = JS_Call(js, setup, jsUndefined(), 1, &native)
            defer { JS_FreeValue(js, installed) }
            guard !JS_IsException(installed) else { return nil }
        }

        deinit {
            JS_FreeContext(js)
            JS_FreeRuntime(rt)
        }

        func evaluate(_ session: ScriptSession) throws(ScriptFailure) -> String? {
            // A serial dispatch queue can move between worker threads.
            JS_UpdateStackTop(rt)
            JS_SetContextOpaque(js, Unmanaged.passUnretained(session).toOpaque())
            defer {
                JS_SetContextOpaque(js, nil)
                withExtendedLifetime(session) {}
            }

            let result = JS_EvalFunction(js, try compile(session.request.code))
            defer { JS_FreeValue(js, result) }
            var failure = JS_IsException(result) ? exception() : nil
            // Finish promise reactions in this transaction. Never run one with the
            // next script's draft, even if the script that queued it threw.
            let value = failure == nil ? describe(result) : nil
            var jobContext: OpaquePointer?
            while !Task.isCancelled && JS_IsJobPending(rt) {
                if JS_ExecutePendingJob(rt, &jobContext) < 0 {
                    let error = exception()
                    if failure == nil { failure = error }
                }
            }
            if let failure { throw failure }
            return value
        }

        /// A block scopes let/const while keeping var and functions in the REPL.
        /// Try a function body for top-level return only if the block did not compile.
        /// JS_EvalFunction consumes the winning bytecode exactly once.
        private func compile(_ code: String) throws(ScriptFailure) -> JSValue {
            func parse(_ source: String) -> JSValue {
                JS_Eval(js, source, source.utf8.count, "oscuru-script.js", JS_EVAL_FLAG_COMPILE_ONLY)
            }
            let block = parse("{\n\(code)\n}")
            if !JS_IsException(block) { return block }
            let failure = exception()
            guard failure.name == "SyntaxError", !Task.isCancelled else { throw failure }
            let body = parse("(function () {\n\(code)\n}).call(undefined)")
            guard !JS_IsException(body) else {
                JS_FreeValue(js, JS_GetException(js))
                throw failure
            }
            return body
        }

        private func describe(_ value: JSValue) -> String? {
            guard !JS_IsUndefined(value), !Task.isCancelled else { return nil }
            let json = JS_JSONStringify(js, value, jsUndefined(), jsUndefined())
            defer { JS_FreeValue(js, json) }
            if JS_IsException(json) { JS_FreeValue(js, JS_GetException(js)) }
            let text = string(js, JS_IsString(json) ? json : value) ?? ""
            return text.count > maxReturnLength ? String(text.prefix(maxReturnLength)) + "…" : text
        }

        private func exception() -> ScriptFailure {
            let error = JS_GetException(js)
            defer { JS_FreeValue(js, error) }
            func property(_ key: String) -> String? {
                guard JS_IsObject(error) else { return nil }
                let value = JS_GetPropertyStr(js, error, key)
                defer { JS_FreeValue(js, value) }
                if JS_IsException(value) {
                    JS_FreeValue(js, JS_GetException(js))
                    return nil
                }
                return JS_IsUndefined(value) ? nil : string(js, value)
            }
            let stack = property("stack") ?? ""
            let location = stack.firstMatch(of: #/oscuru-script\.js:(\d+)(?::(\d+))?/#)
            // Both wrappers add a single line above the script.
            let line = location.flatMap { Int($0.1) }.flatMap { $0 > 1 ? $0 - 1 : nil }
            return ScriptFailure(name: property("name") ?? "Error", message: property("message") ?? string(js, error) ?? "",
                line: line, column: location?.2.flatMap { Int($0) })
        }
    }

    /// Only the prelude receives the native function, never the global object.
    static let prelude = #"""
        (function (native) {
          "use strict";
          delete globalThis.performance;
          delete globalThis.atob;
          delete globalThis.btoa;
          const stringify = JSON.stringify;
          const call = (name, ...args) => native(name, stringify(args));
          const bind = (name) => (...args) => call(name, ...args);
          const group = (prefix, names) => Object.freeze(Object.fromEntries(names.map((name) => [name, bind(prefix + "." + name)])));
          const current = Object.freeze({
            getState: bind("getState"),
            getMetadata: bind("getMetadata"),
            getHistogram: bind("getHistogram"),
            getStatistics: bind("getStatistics"),
            set: bind("set"),
            local: group("local", ["set", "get", "list", "remove", "reset"]),
            crop: bind("crop"),
            frames: group("frames", ["list", "get", "merge", "reset"]),
            reset: bind("reset"),
            revert: bind("revert"),
          });
          const photo = Object.freeze({ current, show: bind("show"), guide: bind("guide"), styles: group("styles", ["list", "get", "apply", "save", "delete"]) });
          const describe = (value) => {
            if (typeof value === "string") return value;
            if (value instanceof Error) return value.name + ": " + value.message;
            try {
              const text = stringify(value);
              return text === undefined ? String(value) : text;
            } catch (error) {
              return String(value);
            }
          };
          const log = (...values) => { call("log", values.map(describe).join(" ")); };
          const define = (name, value) => Object.defineProperty(globalThis, name, { value, writable: false, configurable: false, enumerable: true });
          define("photo", photo);
          define("console", Object.freeze({ log, info: log, warn: log, error: log, debug: log }));
        })
        """#
}

/// The single native call returns a JS value or throws directly into the script.
/// Check Stop on both sides of synchronous work such as rendering.
private func callPhoto(_ context: OpaquePointer?, _: JSValue, _ count: Int32, _ args: UnsafeMutablePointer<JSValue>?) -> JSValue {
    guard let js = context, let args, count == 2, let opaque = JS_GetContextOpaque(js), !Task.isCancelled,
        let name = string(js, args[0]), let json = string(js, args[1]) else { return jsInterrupted(context) }
    let session = Unmanaged<ScriptSession>.fromOpaque(opaque).takeUnretainedValue()
    do {
        guard let arguments = JSONValue(text: json)?.arrayValue else {
            throw ScriptSession.Failure(message: "Invalid arguments for photo.\(name).")
        }
        let value = try session.call(name, arguments)
        if Task.isCancelled { return jsInterrupted(js) }
        if value == .null { return jsUndefined() }
        let text = value.text()
        return JS_ParseJSON(js, text, text.utf8.count, "photo")
    } catch let error as StateError {
        return jsFailure(js, true, error.message, error.message.utf8.count)
    } catch {
        let message = (error as? ScriptSession.Failure)?.message ?? String(describing: error)
        return jsFailure(js, false, message, message.utf8.count)
    }
}

/// A JavaScript string can contain NULs, including in an exception message.
private func string(_ js: OpaquePointer, _ value: JSValue) -> String? {
    var count = 0
    guard let bytes = JS_ToCStringLen(js, &count, value) else {
        JS_FreeValue(js, JS_GetException(js))
        return nil
    }
    defer { JS_FreeCString(js, bytes) }
    return String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self)
}
