import CoreGraphics
import Foundation
import ImageIO
import OscuruCore
import UniformTypeIdentifiers

/// What UI tests run against (`-ui-testing`): a library in a temporary folder with one sample
/// photo, an Apple ID that is already known and has credit, and a model that plays back a short
/// conversation. Nothing touches the network or the App Store.
///
/// The App Store's screenshots are taken on real photos instead (`showcase`).
enum UITesting {
    static var isActive: Bool { ProcessInfo.processInfo.arguments.contains("-ui-testing") }

    static let root: URL = FileManager.default.temporaryDirectory.appending(path: "oscuru-ui-testing-\(UUID().uuidString)", directoryHint: .isDirectory)

    /// The photos the App Store's screenshots are taken on (OSCURU_SHOWCASE, set by that test; the
    /// folder is Tests/Showcase): `library` has the photos the library starts with, `references` the
    /// pictures a new style is made from, and `viewfinder.jpg` is what the camera sees.
    static let showcase: URL? = ProcessInfo.processInfo.environment["OSCURU_SHOWCASE"].map { URL(filePath: $0, directoryHint: .isDirectory) }

    /// The photos the library starts with, oldest first: the showcase's, by name, else copies of the sample.
    static func startingPhotos() -> [(url: URL, name: String)] {
        guard let showcase else {
            guard let sample = samplePhoto() else { return [] }
            return Array(repeating: (url: sample, name: "Lake at dusk.jpg"), count: photoCount)
        }
        return pictures(in: showcase.appending(path: "library", directoryHint: .isDirectory)).map { (url: $0, name: $0.lastPathComponent) }
    }

    /// The pictures a new style starts with, as if chosen in the system's picker (which a test
    /// cannot reach): the showcase's references, else none.
    static func styleReferences() -> [URL] {
        showcase.map { pictures(in: $0.appending(path: "references", directoryHint: .isDirectory)) } ?? []
    }

    /// The file the system picker would return after tapping Lightroom Preset.
    static func pickedPreset() -> URL? {
        guard isActive, let encoded = ProcessInfo.processInfo.environment["OSCURU_PICKED_DNG"], let data = Data(base64Encoded: encoded),
            let type = UTType(filenameExtension: "dng"), PresetImport.contentTypes.contains(type) else { return nil }
        let url = root.appending(path: "Sample.dng")
        return (try? data.write(to: url)) != nil ? url : nil
    }

    /// A Lightroom preset to open at launch, as if from Files (`-ui-testing-preset`): warm, faded,
    /// with a lens correction and a mask that do not carry over.
    static func samplePreset() -> URL? {
        guard ProcessInfo.processInfo.arguments.contains("-ui-testing-preset") else { return nil }
        let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
                crs:Version="16.0" crs:Contrast2012="-15" crs:Shadows2012="+25" crs:Vibrance="-10" crs:LensProfileEnable="1"
                crs:SplitToningHighlightHue="45" crs:SplitToningHighlightSaturation="20" crs:GrainAmount="20">
               <crs:Name><rdf:Alt><rdf:li xml:lang="x-default">Faded Summer</rdf:li></rdf:Alt></crs:Name>
               <crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 25</rdf:li><rdf:li>255, 245</rdf:li></rdf:Seq></crs:ToneCurvePV2012>
               <crs:MaskGroupBasedCorrections><rdf:Seq><rdf:li><rdf:Description crs:What="Correction"/></rdf:li></rdf:Seq></crs:MaskGroupBasedCorrections>
              </rdf:Description>
             </rdf:RDF>
            </x:xmpmeta>
            """
        let url = root.appending(path: "Faded Summer.xmp")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (try? Data(xmp.utf8).write(to: url)) != nil ? url : nil
    }

    private static func pictures(in folder: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "jpg" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// How many copies of the sample photo the library starts with: one, unless a test asks for
    /// more (`-ui-testing-photos 9`) to choose several at once.
    static var photoCount: Int {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-ui-testing-photos"), index + 1 < arguments.count, let count = Int(arguments[index + 1]) else { return 1 }
        return max(1, count)
    }

    static let identity = FixedIdentity(known: Known(token: "ui-test-app-transaction", user: "ui-test"))

    /// Answers the calls the app makes to Oscuru's server outside the agent loop.
    static let transport: HTTPTransport = { request in
        let body: JSONValue
        if request.url.hasSuffix("/v1/balance") {
            body = ["balance": 2.47]
        } else {
            return HTTPResponse(status: 404, body: Data())
        }
        return HTTPResponse(status: 200, body: Data(body.text().utf8))
    }

    /// A landscape drawn in code: sky, sun, hills, water. Enough tone and colour to see an edit.
    /// With the showcase, the camera's photo instead. Either way a file of its own, which a shot
    /// takes away.
    static func samplePhoto() -> URL? {
        if let viewfinder = showcase?.appending(path: "viewfinder.jpg") {
            let copy = FileManager.default.temporaryDirectory.appending(path: "Viewfinder \(UUID().uuidString).jpg")
            do {
                try FileManager.default.copyItem(at: viewfinder, to: copy)
                return copy
            } catch {
                return nil
            }
        }
        let width = 1200
        let height = 800
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        func colour(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: space, components: [r, g, b, a])! }
        // Core Graphics draws from the bottom-left corner.
        let sky = CGGradient(colorsSpace: space, colors: [colour(1, 0.97, 0.9), colour(0.95, 0.88, 0.78), colour(0.43, 0.58, 0.79)] as CFArray, locations: [0, 0.3, 1])!
        context.drawLinearGradient(sky, start: CGPoint(x: 0, y: 330), end: CGPoint(x: 0, y: 800), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        let sun = CGGradient(colorsSpace: space, colors: [colour(1, 1, 0.98), colour(1, 0.94, 0.78, 0.9), colour(1, 0.86, 0.63, 0)] as CFArray, locations: [0, 0.15, 1])!
        context.drawRadialGradient(sun, startCenter: CGPoint(x: 830, y: 450), startRadius: 6, endCenter: CGPoint(x: 830, y: 450), endRadius: 280, options: [])
        func hill(_ fill: CGColor, base: CGFloat, height: CGFloat, frequency: CGFloat, phase: CGFloat) {
            context.setFillColor(fill)
            context.move(to: CGPoint(x: 0, y: 0))
            for x in stride(from: CGFloat(0), through: 1200, by: 8) {
                context.addLine(to: CGPoint(x: x, y: base + sin(x * frequency + phase) * height + sin(x * frequency * 2.7 + phase) * height * 0.3))
            }
            context.addLine(to: CGPoint(x: 1200, y: 0))
            context.fillPath()
        }
        hill(colour(0.49, 0.56, 0.64), base: 375, height: 40, frequency: 0.006, phase: 1)
        hill(colour(0.34, 0.44, 0.37), base: 320, height: 46, frequency: 0.009, phase: 2)
        hill(colour(0.18, 0.29, 0.21), base: 250, height: 34, frequency: 0.0135, phase: 4)
        let water = CGGradient(colorsSpace: space, colors: [colour(0.15, 0.25, 0.35), colour(0.54, 0.66, 0.77)] as CFArray, locations: [0, 1])!
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: 0, width: 1200, height: 180))
        context.drawLinearGradient(water, start: .zero, end: CGPoint(x: 0, y: 180), options: [])
        context.restoreGState()
        hill(colour(0.09, 0.15, 0.11), base: 70, height: 24, frequency: 0.018, phase: 0.5)
        guard let image = context.makeImage() else { return nil }
        let url = FileManager.default.temporaryDirectory.appending(path: "Lake at dusk.jpg")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? url : nil
    }

    /// The sample photo as the stand-in viewfinder shows it (upright, filling a 3:4 frame),
    /// measured the way the camera's live frames are: something for the instruments to show.
    static func sampleStatistics() -> FrameStatistics? {
        let width = 240
        let height = 320
        guard let url = samplePhoto() else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil), let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let scale = max(Double(width) / Double(image.width), Double(height) / Double(image.height))
        let size = CGSize(width: Double(image.width) * scale, height: Double(image.height) * scale)
        context.draw(image, in: CGRect(x: (Double(width) - size.width) / 2, y: (Double(height) - size.height) / 2, width: size.width, height: size.height))
        guard let pixels = context.data else { return nil }
        return FrameStatistics.measure(rgba: UnsafeRawPointer(pixels), rowBytes: context.bytesPerRow, width: width, height: height)
    }
}

/// An Apple ID the App Store has already vouched for.
struct FixedIdentity: Identity {
    let known: Known
    func current() async throws -> Known { known }
    func verify() async throws -> Known { known }
}

/// A model that edits like a colourist would, from a script: one look at the photo, two scripts
/// (the second refines the first), then a closing note. It answers in the app's language, as the
/// real one answers in the person's.
struct ScriptedModel: ModelClient {
    private let italian = Bundle.main.preferredLocalizations.first == "it"
    private func say(_ english: String, _ italiano: String) -> String { italian ? italiano : english }

    func chat(_ request: ChatRequest) async throws -> ChatResponse {
        // Slow enough that the test can say something more while it works.
        try await Task.sleep(for: .milliseconds(2500))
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
