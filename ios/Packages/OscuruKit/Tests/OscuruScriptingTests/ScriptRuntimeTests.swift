import Foundation
import OscuruCore
import XCTest

@testable import OscuruScripting

/// A stand-in for the app: the "photo" is a flat grey whose brightness follows the exposure setting.
private final class FakeHost: ScriptHost, @unchecked Sendable {
    var styles = StyleCollection()
    var defaults = PhotoDefaults()
    var imageRequests: [(state: EditingState, region: ScriptRegion?, maxEdge: Int)] = []
    var maskRequests: [Mask] = []
    var maskCoverage = 0.25
    var analysisCount = 0
    var failRendering = false

    func analysis(of state: EditingState) -> ImageAnalysis? {
        if failRendering { return nil }
        analysisCount += 1
        let level = UInt8(max(0, min(255, (100 * pow(2, state.value("exposureEV"))).rounded())))
        var pixels = Data()
        for _ in 0..<16 { pixels.append(contentsOf: [level, level, level, 255]) }
        return ImageAnalysis(pixels: pixels, width: 4, height: 4)
    }

    func image(of state: EditingState, region: ScriptRegion?, maxEdge: Int) -> Data? {
        if failRendering { return nil }
        imageRequests.append((state, region, maxEdge))
        return Data("jpeg-\(imageRequests.count)".utf8)
    }

    func maskImage(of state: EditingState, mask: Mask, region: ScriptRegion?, maxEdge: Int) -> (jpeg: Data, coverage: Double)? {
        if failRendering { return nil }
        maskRequests.append(mask)
        return (Data("mask-\(maskRequests.count)".utf8), maskCoverage)
    }

    var depthRequests = 0
    func depthImage(of state: EditingState, region: ScriptRegion?, maxEdge: Int) -> Data? {
        if failRendering { return nil }
        depthRequests += 1
        return Data("depth-\(depthRequests)".utf8)
    }

    /// The ways a shot's frames were asked to be merged; nil is given back for a shot that cannot be merged.
    var mergeRequests: [FrameMerge.Way] = []
    var framesGone = false
    func frameReports(of state: EditingState) -> [Int: FrameReport]? {
        guard !framesGone, let way = state.frames?.way else { return nil }
        mergeRequests.append(way)
        return Dictionary(uniqueKeysWithValues: way.use.filter { $0 != way.base }.map { ($0, FrameReport(shift: Double($0), differs: 0.25)) })
    }

    func styleNames() -> [String] { styles.styles.map(\.name) }
    func style(named name: String) -> Style? { styles.named(name) }
    func saveStyle(name: String, state: EditingState) -> Bool {
        styles.save(name: name, look: Look(state: state, defaults: defaults), id: UUID().uuidString, now: Date(timeIntervalSince1970: 0)) != nil
    }
    func deleteStyle(name: String) -> Bool {
        guard let style = styles.named(name) else { return false }
        styles.delete(id: style.id)
        return true
    }
}

final class ScriptRuntimeTests: XCTestCase {
    private var host: FakeHost!
    private var runtime: ScriptRuntime!
    private let info: PhotoInfo = {
        var info = PhotoInfo(
            fileName: "IMG_0001.DNG", typeIdentifier: "com.adobe.raw-image", isRaw: true, width: 4032, height: 3024,
            defaults: PhotoDefaults(temperature: 5200, tint: 8, sharpening: 40, noiseReduction: 50, colorNoiseReduction: 50))
        info.iso = 64
        return info
    }()

    override func setUp() {
        host = FakeHost()
        host.defaults = info.defaults
        runtime = ScriptRuntime(host: host)
    }

    private func run(
        _ code: String, state: EditingState? = nil, before: EditingState? = nil, info: PhotoInfo? = nil, cancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> ScriptOutcome {
        let info = info ?? self.info
        let start = state ?? EditingState(defaults: info.defaults)
        return await runtime.run(ScriptRequest(code: code, state: start, info: info, before: before ?? start), isCancelled: cancelled)
    }

    // MARK: Editing

    func testAScriptChangesTheSettingsAndListsWhatChanged() async {
        let outcome = await run(
            """
            const image = photo.current;
            image.adjust({ exposureEV: 0.35, highlights: -40 });
            image.curves.set("rgb", [[0, 0.03], [0.5, 0.5], [1, 0.98]]);
            image.hsl.adjust("blue", { saturation: -15, luminance: -10 });
            image.grading.set("shadows", { hue: 215, saturation: 0.12 });
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.state.value("exposureEV"), 0.35)
        XCTAssertEqual(outcome.state.hsl["blue"], ["hue": 0, "saturation": -15, "luminance": -10])
        XCTAssertEqual(
            outcome.changes.map(\.path),
            ["global.exposureEV", "global.highlights", "curves.rgb", "hsl.blue.luminance", "hsl.blue.saturation", "grading.shadows.hue", "grading.shadows.saturation"])
    }

    func testAScriptCalibrates() async {
        let outcome = await run(
            """
            const doc = photo.current;
            doc.calibration.set({ redHue: 8, blueSaturation: 25 });
            [doc.calibration.get().blueSaturation, doc.getState().calibration.redHue];
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, "[25,8]")
        XCTAssertEqual(outcome.changes.map(\.path), ["calibration.blueSaturation", "calibration.redHue"])

        let reset = await run("photo.current.calibration.reset(); photo.current.calibration.get().redHue", state: outcome.state)
        XCTAssertEqual(reset.returnValue, "0")
        XCTAssertEqual(reset.state.calibration, EditingState().calibration)
        let wrong = await run("photo.current.calibration.set({ redHue: 150 })")
        XCTAssertEqual(wrong.error?.name, "RangeError")
    }

    func testChangesAreRelativeToTheStateAndStartFromAsShotWhiteBalance() async {
        let outcome = await run(
            """
            const { global } = photo.current.getState();
            photo.current.adjust({ temperature: global.temperature + 400, exposureEV: global.exposureEV + 0.25 });
            """)
        XCTAssertEqual(outcome.state.value("temperature"), 5600)
        XCTAssertEqual(outcome.state.value("exposureEV"), 0.25)
    }

    func testAnErrorDiscardsEverythingAndReportsWhere() async {
        let outcome = await run("photo.current.adjust({ contrast: 30 });\nconsole.log('about to fail');\nphoto.current.adjust({ exposureEV: 99 });")
        XCTAssertEqual(outcome.error?.name, "RangeError")
        XCTAssertEqual(outcome.error?.message, "adjust.exposureEV must be between -5 and 5, got 99")
        XCTAssertEqual(outcome.error?.line, 3)
        XCTAssertEqual(outcome.state.value("contrast"), 0)
        XCTAssertTrue(outcome.changes.isEmpty)
        XCTAssertEqual(outcome.logs, ["about to fail"])
    }

    func testAScriptCanCatchAValidationErrorAndCarryOn() async {
        let outcome = await run(
            """
            try { photo.current.adjust({ saturation: 500 }); } catch (error) { console.log(error.name, error.message); }
            photo.current.adjust({ saturation: 20 });
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.state.value("saturation"), 20)
        XCTAssertEqual(outcome.logs, ["RangeError adjust.saturation must be between -100 and 100, got 500"])
    }

    func testSyntaxErrorsAndUnknownNamesAreReported() async {
        let syntax = await run("photo.current.adjust({")
        XCTAssertEqual(syntax.error?.name, "SyntaxError")
        let unknown = await run("fetch('https://example.com')")
        XCTAssertEqual(unknown.error?.name, "ReferenceError")
        let missing = await run("photo.current.sharpen(3)")
        XCTAssertEqual(missing.error?.name, "TypeError")
    }

    func testRevertResetAndTheRestOfTheAPI() async {
        let outcome = await run(
            """
            const image = photo.current;
            image.adjust({ contrast: 20, temperature: 7000 });
            image.curves.set("red", [[0, 0.1], [1, 1]]);
            image.hsl.adjust("green", { hue: 10 });
            image.grading.set("highlights", { hue: 40, saturation: 0.1 });
            image.grading.configure({ balance: 0.3 });
            image.detail.set({ sharpening: 60 });
            image.crop({ x: 0.1, width: 0.8, angle: 1.5, rotation: 90 });
            const seen = [image.curves.get("red")[0][1], image.hsl.get("green").hue, image.grading.get("highlights").hue, image.detail.get().sharpening];
            image.curves.reset("red");
            image.hsl.reset();
            image.reset("color");
            seen;
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, "[0.1,10,40,60]")
        XCTAssertEqual(outcome.state.curves["red"], [[0, 0], [1, 1]])
        XCTAssertEqual(outcome.state.hsl["green"]?["hue"], 0)
        XCTAssertEqual(outcome.state.value("temperature"), 5200)
        XCTAssertEqual(outcome.state.value("contrast"), 20)
        XCTAssertEqual(outcome.state.grading.balance, 0.3)
        XCTAssertEqual(outcome.state.detail["sharpening"], 60)
        XCTAssertEqual(outcome.state.crop.rotation, 90)

        let reverted = await run("photo.current.adjust({ contrast: 50 }); photo.current.revert(); photo.current.getState().global.contrast")
        XCTAssertEqual(reverted.returnValue, "0")
        XCTAssertTrue(reverted.changes.isEmpty)
    }

    func testMetadataIsWhatThePhotoReported() async {
        let outcome = await run("const m = photo.current.getMetadata(); [m.isRaw, m.iso, m.asShot.temperature, m.width, 'defaults' in m]")
        XCTAssertEqual(outcome.returnValue, "[true,64,5200,4032,false]")
    }

    // MARK: Looking and measuring

    func testStatisticsFollowTheScriptsOwnChanges() async {
        let outcome = await run(
            """
            const before = photo.current.getStatistics().meanLuminance;
            photo.current.adjust({ exposureEV: 1 });
            const after = photo.current.getStatistics().meanLuminance;
            const again = photo.current.getHistogram().highlightClipping;
            [before < 0.45, after > 0.7, again];
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, "[true,true,0]")
        // Measured once per distinct state, not once per call.
        XCTAssertEqual(host.analysisCount, 2)
    }

    func testShowQueuesPicturesOfTheCurrentBeforeAndOriginalPhoto() async {
        var before = EditingState(defaults: info.defaults)
        try! before.adjust(["contrast": 11])
        var start = before
        try! start.adjust(["contrast": 22])
        try! start.setCrop(["rotation": 90])
        let outcome = await run(
            """
            photo.current.adjust({ contrast: 33 });
            photo.show();
            photo.show("before");
            photo.show("original", { region: { x: 0.25, y: 0.25, width: 0.5, height: 0.5 }, maxEdge: 5000 });
            """, state: start, before: before)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.shown.count, 3)
        XCTAssertEqual(host.imageRequests.map { $0.state.value("contrast") }, [33, 11, 0])
        // The original keeps the framing, so it lines up with the edited photo.
        XCTAssertEqual(host.imageRequests[2].state.crop.rotation, 90)
        XCTAssertEqual(host.imageRequests[2].region, ScriptRegion(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        XCTAssertEqual(host.imageRequests[0].maxEdge, Prompt.defaultImageEdge)
        XCTAssertEqual(host.imageRequests[2].maxEdge, Prompt.maxImageEdge)
        XCTAssertTrue(outcome.shown[0].label.contains("picture 1"))
        XCTAssertTrue(outcome.shown[2].label.contains("original"))
        XCTAssertTrue(outcome.shown[2].label.contains("region"))
        XCTAssertEqual(outcome.shown[1].jpeg, Data("jpeg-2".utf8))
    }

    func testGrainHalationAndLocalAdjustmentsFromAScript() async {
        let outcome = await run(
            """
            const image = photo.current;
            image.grain.set({ amount: 20, size: 15 });
            image.halation.set({ amount: 12 });
            image.local.set("pagoda", { mask: { area: { type: "radial", x: 0.55, y: 0.4, width: 0.3, height: 0.6 } }, adjust: { exposureEV: 0.4, clarity: 15 } });
            image.local.set("sky", { mask: { area: { type: "linear", from: [0.5, 0], to: [0.5, 0.4] }, luminance: { from: 0.5, to: 1 } }, adjust: { exposureEV: -0.3 } });
            image.local.set("pagoda", { adjust: { dehaze: 10 } });
            image.local.remove("sky");
            ({ grain: image.grain.get().amount, names: image.local.list().map((l) => l.name), pagoda: image.local.get("PAGODA").adjust });
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.state.grain["amount"], 20)
        XCTAssertEqual(outcome.state.halation["amount"], 12)
        XCTAssertEqual(outcome.state.local.map(\.name), ["pagoda"])
        XCTAssertEqual(outcome.state.local.first?.adjust["dehaze"], 10)
        XCTAssertEqual(outcome.state.local.first?.adjust["exposureEV"], 0.4)
        XCTAssertTrue(outcome.returnValue?.contains("\"names\":[\"pagoda\"]") ?? false)
        XCTAssertEqual(outcome.changes.map(\.path), ["grain.amount", "grain.size", "halation.amount", "local"])

        let mistake = await run("photo.current.local.set('face', { adjust: { exposureEV: 0.2 } })")
        XCTAssertEqual(mistake.error?.name, "RangeError")
        XCTAssertTrue(mistake.error?.message.contains("needs a mask") ?? false)
    }

    func testColourToolsInsideAMaskFromAScript() async {
        let outcome = await run(
            """
            const image = photo.current;
            image.local.set("skin", {
              mask: { area: { type: "people" }, color: { hue: 25, range: 50 } },
              adjust: { hue: 4, uniformity: 30 },
              hsl: { red: { hue: 10 } },
              grading: { shadows: { hue: 200, saturation: 0.1 }, balance: 0.2 },
              curves: { rgb: [[0, 0.05], [1, 0.95]] },
            });
            image.local.set("skin", { hsl: { red: { saturation: -10 } } });
            image.local.get("skin");
            """)
        XCTAssertNil(outcome.error)
        let skin = outcome.state.local.first
        XCTAssertEqual(skin?.adjust["uniformity"], 30)
        XCTAssertEqual(skin?.hsl["red"], ["hue": 10, "saturation": -10, "luminance": 0], "hsl values left out keep theirs")
        XCTAssertEqual(skin?.grading.shadows["hue"], 200)
        XCTAssertEqual(skin?.grading.balance, 0.2)
        XCTAssertEqual(skin?.curves["rgb"], [[0, 0.05], [1, 0.95]])
        XCTAssertTrue(outcome.returnValue?.contains("\"hsl\":{\"red\"") ?? false)

        let mistake = await run("photo.current.local.set('jacket', { mask: { area: { type: 'subject' } }, adjust: { uniformity: 40 } })")
        XCTAssertEqual(mistake.error?.name, "RangeError")
        XCTAssertTrue(mistake.error?.message.contains("needs one: mask.color") ?? false)
    }

    func testShowingAMaskSaysHowMuchItCovers() async {
        let outcome = await run(
            """
            photo.current.local.set("face", { mask: { area: { type: "subject" } } });
            photo.show("mask", { mask: "face" });
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(host.maskRequests.map(\.area.type), ["subject"])
        XCTAssertEqual(outcome.shown.count, 1)
        XCTAssertTrue(outcome.shown[0].label.contains("covers 25% of the frame"))
        XCTAssertEqual(outcome.shown[0].jpeg, Data("mask-1".utf8))

        host.maskCoverage = 0
        let empty = await run(
            """
            photo.current.local.set("face", { mask: { area: { type: "people" } } });
            photo.show("mask", { mask: "face" });
            """)
        XCTAssertTrue(empty.shown.first?.label.contains("It is empty") ?? false)

        let unnamed = await run("photo.show('mask')")
        XCTAssertTrue(unnamed.error?.message.contains("needs options.mask") ?? false)
        let unknown = await run("photo.show('mask', { mask: 'nobody' })")
        XCTAssertTrue(unknown.error?.message.contains("no local adjustment named") ?? false)
        let misplaced = await run("photo.current.local.set('a', { mask: { area: { type: 'frame' } } }); photo.show('current', { mask: 'a' })")
        XCTAssertTrue(misplaced.error?.message.contains("only for show(\"mask\"") ?? false)
    }

    func testAShotsFramesAreListedLookedAtAndMergedAnotherWay() async {
        // Four frames, the second two stops darker, as the camera merged them: around the first, all in.
        var shot = PhotoInfo(fileName: "Night.dng", typeIdentifier: "com.adobe.raw-image", isRaw: true, width: 4032, height: 3024)
        let camera = FrameMerge.Way(base: 1, use: [1, 2, 3, 4])
        shot.frameSet = FrameSet(
            frames: [
                FrameSet.Frame(time: 1.0 / 30, iso: 400), FrameSet.Frame(time: 1.0 / 120, iso: 400, light: 0.25, after: 0.5),
                FrameSet.Frame(time: 1.0 / 30, iso: 400, after: 1, sharpness: 0.4), FrameSet.Frame(time: 1.0 / 30, iso: 400, after: 1.5),
            ], merge: camera)
        shot.defaults.frames = FrameMerge(way: camera)
        let outcome = await run(
            """
            const frames = photo.current.frames;
            const listed = frames.list();
            photo.show("frame", { frame: 2 });
            const report = frames.merge({ base: 4, use: [1, 2, 4], combine: "median", areas: [{ mask: { area: { type: "subject" } }, combine: "robust", use: [4] }] });
            [listed.length, listed[1].stops, listed[2].sharpness, listed[0].base, photo.current.getMetadata().framesKept, report.merged, report.frames.map((f) => f.frame), report.highlightStops, frames.get().combine]
            """, info: shot)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, #"[4,-2,0.4,true,true,3,[1,2],2,"median"]"#)
        XCTAssertEqual(outcome.state.frames?.way, FrameMerge.Way(base: 4, use: [1, 2, 4], align: .camera, combine: .median))
        XCTAssertEqual(outcome.state.frames?.areas.first?.way, FrameMerge.Way(base: 4, use: [4], align: .tiles, combine: .robust))
        XCTAssertEqual(host.mergeRequests, [FrameMerge.Way(base: 4, use: [1, 2, 4], align: .camera, combine: .median)], "merged at once, so the script learns what it gave")
        XCTAssertTrue(outcome.changes.contains { $0.path == "frames.combine" })
        // The frame shown is that frame alone, with the rest of the settings as they are.
        XCTAssertEqual(host.imageRequests.first?.state.frames, FrameMerge(way: .single(2)))
        XCTAssertTrue(outcome.shown.first?.label.contains("frame 2 of 4 alone") ?? false)
        XCTAssertTrue(outcome.shown.first?.label.contains("1/120 s") ?? false)

        // Back to the camera's own way.
        let reset = await run("photo.current.frames.reset(); photo.current.frames.get().use", state: outcome.state, info: shot)
        XCTAssertEqual(reset.returnValue, "[1,2,3,4]")

        // A refused merge changes nothing, and says why.
        let wrong = await run(#"photo.current.frames.merge({ use: [2, 3] })"#, info: shot)
        XCTAssertTrue(wrong.error?.message.contains("not among the frames used") ?? false)
        XCTAssertEqual(wrong.state.frames, FrameMerge(way: camera))

        // Frames that were discarded can be listed, not merged or looked at.
        shot.frameSet?.kept = false
        let gone = await run(#"const count = photo.current.frames.list().length; photo.current.frames.merge({ combine: "mean" }); count"#, info: shot)
        XCTAssertTrue(gone.error?.message.contains("discarded") ?? false)
        let look = await run(#"photo.show("frame", { frame: 1 })"#, info: shot)
        XCTAssertTrue(look.error?.message.contains("discarded") ?? false)

        // A photo without frames has an empty list, and nothing to merge.
        let plain = await run("photo.current.frames.list().length")
        XCTAssertEqual(plain.returnValue, "0")
        let none = await run(#"photo.current.frames.merge({ combine: "mean" })"#)
        XCTAssertTrue(none.error?.message.contains("no frames to merge") ?? false)
    }

    func testShowingDepthGivesTheScaleOfDepthRanges() async {
        let outcome = await run(
            """
            photo.show("depth");
            photo.current.local.set("haze", { mask: { area: { type: "frame" }, depth: { from: 0.6, to: 1 } }, adjust: { dehaze: 20 } });
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.shown.map(\.jpeg), [Data("depth-1".utf8)])
        XCTAssertTrue(outcome.shown[0].label.contains("black (nearest) to white (farthest)"))
        XCTAssertEqual(outcome.state.local.first?.mask.depth?.from, 0.6)
    }

    func testShowRejectsBadArguments() async {
        let kind = await run("photo.show('negative')")
        XCTAssertEqual(kind.error?.name, "RangeError")
        let region = await run("photo.show('current', { region: { x: 0.8, y: 0, width: 0.5, height: 1 } })")
        XCTAssertTrue(region.error?.message.contains("inside the frame") ?? false)
        let option = await run("photo.show('current', { zoom: 2 })")
        XCTAssertTrue(option.error?.message.contains("no option \"zoom\"") ?? false)
    }

    func testARenderingFailureIsAnErrorTheScriptCanRead() async {
        host.failRendering = true
        let outcome = await run("photo.current.getStatistics()")
        XCTAssertEqual(outcome.error?.name, "Error")
        XCTAssertTrue(outcome.error?.message.contains("could not be rendered") ?? false)
    }

    // MARK: Styles

    func testStylesCanBeSavedListedAppliedAndDeleted() async {
        let saved = await run(
            """
            photo.current.adjust({ contrast: 25, temperature: 5700 });
            photo.current.grading.set("shadows", { hue: 220, saturation: 0.1 });
            photo.styles.save("Warm film");
            photo.styles.list();
            """)
        XCTAssertNil(saved.error)
        XCTAssertEqual(saved.returnValue, "[\"Warm film\"]")

        var other = EditingState(defaults: info.defaults)
        try! other.setCrop(["rotation": 180])
        let applied = await run("photo.styles.apply('warm FILM'); photo.current.getState().global.contrast", state: other)
        XCTAssertEqual(applied.returnValue, "25")
        XCTAssertEqual(applied.state.value("temperature"), 5700)
        XCTAssertEqual(applied.state.grading.shadows["hue"], 220)
        XCTAssertEqual(applied.state.crop.rotation, 180)

        // What it is made of, without putting it on the photo.
        let read = await run(
            "const style = photo.styles.get('warm film'); [style.look.global.contrast, style.look.temperatureShift, 'exposureEV' in style.look.global, photo.current.getState().global.contrast]",
            state: other)
        XCTAssertNil(read.error)
        XCTAssertEqual(read.returnValue, "[25,\(Int(5700 - info.defaults.temperature)),false,0]", "a style keeps no exposure: each photo has its own")
        XCTAssertEqual(read.state, other, "reading a style changes nothing")
        let unknown = await run("photo.styles.get('Nope')")
        XCTAssertTrue(unknown.error?.message.contains("Saved styles: Warm film") ?? false)

        let missing = await run("photo.styles.apply('Nope')")
        XCTAssertTrue(missing.error?.message.contains("Saved styles: Warm film") ?? false)
        let deleted = await run("photo.styles.delete('Warm film'); photo.styles.list().length")
        XCTAssertEqual(deleted.returnValue, "0")
    }

    // MARK: The guide

    func testTheGuideListsItsTopicsAndGivesANote() async {
        let index = await run("photo.guide()")
        XCTAssertNil(index.error)
        XCTAssertTrue(index.returnValue?.contains("black-and-white") ?? false)
        let skin = await run("photo.guide('Skin')")
        XCTAssertNil(skin.error)
        XCTAssertTrue(skin.returnValue?.contains("hue") ?? false)
        XCTAssertTrue(skin.changes.isEmpty)
        let unknown = await run("photo.guide('sky replacement')")
        XCTAssertTrue(unknown.error?.message.contains("There is no guide on \"sky replacement\"") ?? false)
        XCTAssertTrue(unknown.error?.message.contains("- skin:") ?? false)
        let wrong = await run("photo.guide(3)")
        XCTAssertNotNil(wrong.error)
    }

    /// The guide's worked examples are scripts the model may copy: each runs as written.
    func testTheGuidesWorkedExamplesRun() async {
        for example in Guide.examples {
            let outcome = await run(example.code)
            XCTAssertNil(outcome.error, "\(example.title): \(outcome.error?.message ?? "")")
            XCTAssertFalse(outcome.changes.isEmpty, example.title)
        }
    }

    // MARK: The environment

    func testTheContextIsAREPL() async {
        _ = await run("var runs = 1; function double(x) { return x * 2 } globalThis.note = 'kept'; const local = 5; let other = 6;")
        let second = await run("const local = 50; runs += 1; [runs, double(21), note, local, typeof other]")
        XCTAssertNil(second.error)
        XCTAssertEqual(second.returnValue, "[2,42,\"kept\",50,\"undefined\"]")
    }

    func testAScriptWrittenAsAFunctionBodyStillRuns() async {
        let outcome = await run("photo.current.adjust({ contrast: 5 });\nreturn { ok: true };")
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, "{\"ok\":true}")
        XCTAssertEqual(outcome.state.value("contrast"), 5)
    }

    func testThereIsNothingToReachBesidesPhotoAndConsole() async {
        let outcome = await run(
            """
            [typeof fetch, typeof XMLHttpRequest, typeof require, typeof process, typeof setTimeout, typeof __oscuruNative, typeof importScripts]
            """)
        XCTAssertEqual(outcome.returnValue, "[\"undefined\",\"undefined\",\"undefined\",\"undefined\",\"undefined\",\"undefined\",\"undefined\"]")
        let frozen = await run("photo.current.adjust = 1; photo.styles.list = 2; [typeof photo.current.adjust, typeof photo.styles.list]")
        XCTAssertEqual(frozen.returnValue, "[\"function\",\"function\"]")
        let rebound = await run("photo = null; typeof photo.current.adjust")
        XCTAssertEqual(rebound.returnValue, "\"function\"")
    }

    func testConsoleOutputAndReturnValuesComeBackAsText() async {
        let outcome = await run("console.log('iso', photo.current.getMetadata().iso, { a: [1, 2] }, null); console.warn(new Error('careful')); 'done'")
        XCTAssertEqual(outcome.logs, ["iso 64 {\"a\":[1,2]} null", "Error: careful"])
        XCTAssertEqual(outcome.returnValue, "\"done\"")
        let nothing = await run("photo.current.adjust({ contrast: 1 });")
        XCTAssertNil(nothing.returnValue)
    }

    // MARK: Stopping

    func testACancelledScriptStopsAtItsNextAPICallAndChangesNothing() async {
        let flag = Flag()
        let outcome = await run(
            "photo.current.adjust({ contrast: 10 }); for (;;) { photo.current.getState(); }",
            cancelled: {
                flag.tick()
                return flag.count > 20
            })
        XCTAssertEqual(outcome.error?.name, "Cancelled")
        XCTAssertEqual(outcome.state.value("contrast"), 0)
    }

    func testAnEndlessLoopIsAbandonedAndTheNextScriptGetsAFreshContext() async {
        runtime.abandonAfter = 0.3
        let flag = Flag()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { flag.set() }
        let started = Date()
        let stuck = await run("var leftover = 1; while (true) {}", cancelled: { flag.isSet })
        XCTAssertEqual(stuck.error?.name, "Cancelled")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        let next = await run("typeof leftover")
        XCTAssertNil(next.error)
        XCTAssertEqual(next.returnValue, "\"undefined\"")
    }

    func testALongScriptIsNotCutShort() async {
        let outcome = await run("let total = 0; for (let i = 0; i < 3000000; i++) { total += i % 7; } total")
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, "8999994")
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private(set) var count = 0

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    func tick() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
