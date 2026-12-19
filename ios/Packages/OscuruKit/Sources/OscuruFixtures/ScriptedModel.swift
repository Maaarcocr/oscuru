import Foundation
import OscuruCore

/// A model that edits like a colourist would, from a script: one look at the photo, two scripts
/// (the second refines the first), then a closing note. It answers in the app's language, as the
/// real one answers in the person's.
public struct ScriptedModel: ModelClient {
    /// Answers in Italian, as the real model answers in the person's language.
    public let italian: Bool
    /// How long each answer takes: long enough in UI tests to say something more while it works.
    public let delay: Double

    public init(italian: Bool = false, delay: Double = 2.5) {
        self.italian = italian
        self.delay = delay
    }

    private func say(_ english: String, _ italiano: String) -> String { italian ? italiano : english }

    public func chat(_ request: ChatRequest) async throws -> ChatResponse {
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        // The latest instruction: its words come before the photo's context.
        var turnStart = 0
        var instruction = ""
        for (index, item) in request.input.enumerated() {
            let text = item["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            guard item["role"] == "user", let marker = text.range(of: "[Photo context]\n") else { continue }
            turnStart = index
            instruction = String(text[..<marker.lowerBound])
        }
        let callsSoFar = request.input[turnStart...].filter { $0["type"] == "function_call_output" }.count

        // What it returns, as a model returns it in the Responses format: its words, then its call.
        func words(_ text: String) -> JSONValue {
            ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": .string(text)]]]
        }
        func call(_ code: String, saying: String) -> ChatResponse {
            let arguments: JSONValue = ["code": .string(code)]
            let call: JSONValue = ["type": "function_call", "call_id": .string("call-\(turnStart)-\(callsSoFar)"), "name": .string(Prompt.toolName), "arguments": .string(arguments.text())]
            return ChatResponse(
                id: "scripted", model: request.model, output: saying.isEmpty ? [call] : [words(saying), call], usage: Usage(promptTokens: 6200, completionTokens: 310, cost: 0.0154))
        }
        func note(_ text: String) -> ChatResponse {
            ChatResponse(id: "scripted", model: request.model, output: [words(text)], usage: Usage(promptTokens: 8100, completionTokens: 90, cost: 0.0171))
        }

        // A style being made: the look on the copy it is made on, saved under a name of its own.
        if instruction.hasPrefix("[New style]") {
            let name = say("Golden Hour", "Ora d’oro")
            if callsSoFar == 0 {
                return call(
                    """
                    photo.current.set({ Contrast2012: 12, Vibrance: -8 });
                    photo.current.set({ SplitToningHighlightHue: 42, SplitToningHighlightSaturation: 22, ColorGradeMidtoneHue: 36, ColorGradeMidtoneSat: 8 });
                    photo.current.set({ SplitToningShadowHue: 28, SplitToningShadowSaturation: 6 });
                    photo.styles.save("\(name)");
                    """, saying: say("Warming the light and holding the colour back.", "Scaldo la luce e trattengo un po’ il colore."))
            }
            return note(
                say(
                    "\(name): warm, low sun in the highlights, quieter colour and a little more contrast.",
                    "\(name): sole basso e caldo nelle luci, colori più quieti e un po’ più di contrasto."))
        }
        if instruction.lowercased().contains("style") {
            if callsSoFar == 0 { return call("photo.styles.save(\"Dusk\");\nphoto.styles.list();", saying: "") }
            return note(say("Saved this look as the style “Dusk”. You can put it on any photo.", "Ho salvato questo look come stile “Dusk”. Puoi metterlo su qualsiasi foto."))
        }
        // The sky alone, through a mask the phone's models find: what shows masks working on a device.
        if instruction.lowercased().contains("sky") || instruction.lowercased().contains("cielo") {
            if callsSoFar == 0 {
                return call(
                    """
                    photo.current.local.set("Sky", { mask: { area: { type: "sky" } }, settings: { LocalExposure2012: -0.5, LocalSaturation: 12, LocalTemperature: -8 } });
                    photo.show("mask", { mask: "Sky" });
                    """, saying: say("Finding the sky and deepening it.", "Trovo il cielo e lo rendo più profondo."))
            }
            return note(say("The sky is half a stop darker and a little bluer; the rest is as it was.", "Il cielo è mezzo stop più scuro e un po’ più blu; il resto è com’era."))
        }
        switch callsSoFar {
        case 0:
            return call(
                """
                const image = photo.current;
                const { develop } = image.getState();
                const before = image.getStatistics();
                image.set({
                  Exposure2012: before.highlightClipping > 0.02 ? develop.Exposure2012 - 0.25 : develop.Exposure2012,
                  Highlights2012: -45,
                  Shadows2012: 28,
                  Contrast2012: 8,
                  Vibrance: -6,
                });
                image.set({ ToneCurvePV2012: [[0, 8], [64, 54], [128, 128], [192, 204], [255, 250]] });
                image.set({ SplitToningShadowHue: 215, SplitToningShadowSaturation: 14, SplitToningHighlightHue: 40, SplitToningHighlightSaturation: 10 });
                const after = image.getStatistics();
                ({ clippingBefore: before.highlightClipping, clippingAfter: after.highlightClipping });
                """, saying: say("Starting with a restrained cinematic grade.", "Comincio con un look cinematografico misurato."))
        case 1:
            return call(
                """
                photo.current.set({ SaturationAdjustmentBlue: -10, LuminanceAdjustmentBlue: -6, PostCropVignetteAmount: -18 });
                photo.show("current", { region: { x: 0.5, y: 0.2, width: 0.4, height: 0.4 } });
                """,
                saying: say(
                    "The sky is back. Calming the blues a little and checking the light up close.",
                    "Il cielo è tornato. Calmo un po’ i blu e controllo la luce da vicino."))
        default:
            return note(
                say(
                    "I pulled the highlights down to bring the sky back, opened the shadows, and added a gentle S-curve. Shadows lean cool and highlights warm for the cinematic feel, with the blues held back so it stays natural.",
                    "Ho abbassato le alte luci per riportare il cielo, aperto le ombre e aggiunto una leggera curva a S. Ombre fredde e luci calde per l’effetto cinematografico, con i blu trattenuti perché resti naturale."
                ))
        }
    }
}
