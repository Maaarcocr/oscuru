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
    var onAnalysis: (() -> Void)?
    var failRendering = false

    func analysis(of state: EditingState) -> ImageAnalysis? {
        if failRendering { return nil }
        analysisCount += 1
        onAnalysis?()
        let level = UInt8(max(0, min(255, (100 * pow(2, state.value("Exposure2012"))).rounded())))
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
        _ code: String, state: EditingState? = nil, before: EditingState? = nil, info: PhotoInfo? = nil
    ) async -> ScriptOutcome {
        let info = info ?? self.info
        let start = state ?? EditingState(defaults: info.defaults)
        return await runtime.run(ScriptRequest(code: code, state: start, info: info, before: before ?? start))
    }

    // MARK: Editing

    func testAScriptChangesTheSettingsAndListsWhatChanged() async {
        let outcome = await run(
            """
            const image = photo.current;
            image.set({ Exposure2012: 0.35, Highlights2012: -40 });
            image.set({ ToneCurvePV2012: [[0, 8], [128, 128], [255, 250]] });
            image.set({ SaturationAdjustmentBlue: -15, LuminanceAdjustmentBlue: -10 });
            image.set({ SplitToningShadowHue: 215, SplitToningShadowSaturation: 12 });
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.state.value("Exposure2012"), 0.35)
        XCTAssertEqual(outcome.state.value("SaturationAdjustmentBlue"), -15)
        XCTAssertEqual(
            outcome.changes.map(\.path),
            [
                "develop.Exposure2012", "develop.Highlights2012", "develop.LuminanceAdjustmentBlue", "develop.SaturationAdjustmentBlue",
                "develop.SplitToningShadowHue", "develop.SplitToningShadowSaturation", "develop.ToneCurvePV2012",
            ])
    }

    func testAScriptCalibrates() async {
        let outcome = await run(
            """
            const doc = photo.current;
            doc.set({ RedHue: 8, BlueSaturation: 25 });
            [doc.getState().develop.BlueSaturation, doc.getState().develop.RedHue];
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, "[25,8]")
        XCTAssertEqual(outcome.changes.map(\.path), ["develop.BlueSaturation", "develop.RedHue"])

        let reset = await run("photo.current.reset('calibration'); photo.current.getState().develop.RedHue", state: outcome.state)
        XCTAssertEqual(reset.returnValue, "0")
        let named = await run("photo.current.reset(['BlueSaturation']); photo.current.getState().develop.RedHue", state: outcome.state)
        XCTAssertEqual(named.returnValue, "8")
        XCTAssertEqual(named.state.value("BlueSaturation"), 0)
        let wrong = await run("photo.current.set({ RedHue: 150 })")
        XCTAssertEqual(wrong.error?.name, "RangeError")
        let notASetting = await run("photo.current.reset(['Bogus'])")
        XCTAssertNotNil(notASetting.error)
    }

    func testChangesAreRelativeToTheStateAndStartFromAsShotWhiteBalance() async {
        let outcome = await run(
            """
            const { develop } = photo.current.getState();
            photo.current.set({ Temperature: develop.Temperature + 400, Exposure2012: develop.Exposure2012 + 0.25 });
            """)
        XCTAssertEqual(outcome.state.value("Temperature"), 5600)
        XCTAssertEqual(outcome.state.value("Exposure2012"), 0.25)
    }

    func testAnErrorDiscardsEverythingAndReportsWhere() async {
        let outcome = await run("photo.current.set({ Contrast2012: 30 });\nconsole.log('about to fail');\nphoto.current.set({ Exposure2012: 99 });")
        XCTAssertEqual(outcome.error?.name, "RangeError")
        XCTAssertEqual(outcome.error?.message, "set.Exposure2012 must be between -5 and 5, got 99")
        XCTAssertEqual(outcome.error?.line, 3)
        XCTAssertEqual(outcome.state.value("Contrast2012"), 0)
        XCTAssertTrue(outcome.changes.isEmpty)
        XCTAssertEqual(outcome.logs, ["about to fail"])
    }

    func testAScriptCanCatchAValidationErrorAndCarryOn() async {
        let outcome = await run(
            """
            try { photo.current.set({ Saturation: 500 }); } catch (error) { console.log(error.name, error.message); }
            photo.current.set({ Saturation: 20 });
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.state.value("Saturation"), 20)
        XCTAssertEqual(outcome.logs, ["RangeError set.Saturation must be between -100 and 100, got 500"])
    }

    func testSyntaxErrorsAndUnknownNamesAreReported() async {
        let syntax = await run("photo.current.set({")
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
            image.set({ Contrast2012: 20, Temperature: 7000, ToneCurvePV2012Red: [[0, 25], [255, 255]], HueAdjustmentGreen: 10 });
            image.set({ SplitToningHighlightHue: 40, SplitToningHighlightSaturation: 10, SplitToningBalance: 30, Sharpness: 60 });
            image.crop({ x: 0.1, width: 0.8, angle: 1.5, rotation: 90 });
            const d = image.getState().develop;
            const seen = [d.ToneCurvePV2012Red[0][1], d.HueAdjustmentGreen, d.SplitToningHighlightHue, d.Sharpness];
            image.reset(["ToneCurvePV2012Red"]);
            image.reset("hsl");
            image.reset("whiteBalance");
            seen;
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, "[25,10,40,60]")
        XCTAssertEqual(outcome.state.develop.curve("ToneCurvePV2012Red"), [[0, 0], [255, 255]])
        XCTAssertEqual(outcome.state.value("HueAdjustmentGreen"), 0)
        XCTAssertEqual(outcome.state.value("Temperature"), 5200)
        XCTAssertEqual(outcome.state.value("Contrast2012"), 20)
        XCTAssertEqual(outcome.state.value("SplitToningBalance"), 30)
        XCTAssertEqual(outcome.state.value("Sharpness"), 60)
        XCTAssertEqual(outcome.state.crop.rotation, 90)

        let reverted = await run("photo.current.set({ Contrast2012: 50 }); photo.current.revert(); photo.current.getState().develop.Contrast2012")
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
            photo.current.set({ Exposure2012: 1 });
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
        try! before.set(["Contrast2012": 11])
        var start = before
        try! start.set(["Contrast2012": 22])
        try! start.setCrop(["rotation": 90])
        let outcome = await run(
            """
            photo.current.set({ Contrast2012: 33 });
            photo.show();
            photo.show("before");
            photo.show("original", { region: { x: 0.25, y: 0.25, width: 0.5, height: 0.5 }, maxEdge: 5000 });
            """, state: start, before: before)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.shown.count, 3)
        XCTAssertEqual(host.imageRequests.map { $0.state.value("Contrast2012") }, [33, 11, 0])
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
            image.set({ GrainAmount: 20, GrainSize: 15, HalationAmount: 12 });
            image.local.set("pagoda", { mask: { area: { type: "radial", x: 0.55, y: 0.4, width: 0.3, height: 0.6 } }, settings: { LocalExposure2012: 0.4, LocalClarity2012: 15 } });
            image.local.set("sky", { mask: { area: { type: "linear", from: [0.5, 0], to: [0.5, 0.4] }, luminance: { from: 0.5, to: 1 } }, settings: { LocalExposure2012: -0.3 } });
            image.local.set("pagoda", { settings: { LocalDehaze: 10 } });
            image.local.remove("sky");
            ({ grain: image.getState().develop.GrainAmount, names: image.local.list().map((l) => l.name), pagoda: image.local.get("PAGODA").settings });
            """)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.state.value("GrainAmount"), 20)
        XCTAssertEqual(outcome.state.value("HalationAmount"), 12)
        XCTAssertEqual(outcome.state.local.map(\.name), ["pagoda"])
        XCTAssertEqual(outcome.state.local.first?.develop["LocalDehaze"], 10)
        XCTAssertEqual(outcome.state.local.first?.develop["LocalExposure2012"], 0.4)
        XCTAssertTrue(outcome.returnValue?.contains("\"names\":[\"pagoda\"]") ?? false)
        XCTAssertEqual(outcome.changes.map(\.path), ["develop.GrainAmount", "develop.GrainSize", "develop.HalationAmount", "local"])

        let mistake = await run("photo.current.local.set('face', { settings: { LocalExposure2012: 0.2 } })")
        XCTAssertEqual(mistake.error?.name, "RangeError")
        XCTAssertTrue(mistake.error?.message.contains("needs a mask") ?? false)
    }

    func testColourToolsInsideAMaskFromAScript() async {
        let outcome = await run(
            """
            const image = photo.current;
            image.local.set("skin", {
              mask: { area: { type: "people" }, color: { hue: 25, range: 50 } },
              settings: {
                LocalHue: 4, LocalUniformity: 30, HueAdjustmentRed: 10,
                SplitToningShadowHue: 200, SplitToningShadowSaturation: 10, SplitToningBalance: 20,
                ToneCurvePV2012: [[0, 13], [255, 242]],
              },
            });
            image.local.set("skin", { settings: { SaturationAdjustmentRed: -10 } });
            image.local.get("skin");
            """)
        XCTAssertNil(outcome.error)
        let skin = outcome.state.local.first
        XCTAssertEqual(skin?.develop["LocalUniformity"], 30)
        XCTAssertEqual(skin?.develop["HueAdjustmentRed"], 10, "values left out keep theirs")
        XCTAssertEqual(skin?.develop["SaturationAdjustmentRed"], -10)
        XCTAssertEqual(skin?.develop["SplitToningShadowHue"], 200)
        XCTAssertEqual(skin?.develop["SplitToningBalance"], 20)
        XCTAssertEqual(skin?.develop.curve("ToneCurvePV2012"), [[0, 13], [255, 242]])
        XCTAssertTrue(outcome.returnValue?.contains("\"HueAdjustmentRed\":10") ?? false)

        let mistake = await run("photo.current.local.set('jacket', { mask: { area: { type: 'subject' } }, settings: { LocalUniformity: 40 } })")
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
            photo.current.local.set("haze", { mask: { area: { type: "frame" }, depth: { from: 0.6, to: 1 } }, settings: { LocalDehaze: 20 } });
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
            photo.current.set({ Contrast2012: 25, Temperature: 5700, SplitToningShadowHue: 220, SplitToningShadowSaturation: 10 });
            photo.styles.save("Warm film");
            photo.styles.list();
            """)
        XCTAssertNil(saved.error)
        XCTAssertEqual(saved.returnValue, "[\"Warm film\"]")

        var other = EditingState(defaults: info.defaults)
        try! other.setCrop(["rotation": 180])
        let applied = await run("photo.styles.apply('warm FILM'); photo.current.getState().develop.Contrast2012", state: other)
        XCTAssertEqual(applied.returnValue, "25")
        XCTAssertEqual(applied.state.value("Temperature"), 5700)
        XCTAssertEqual(applied.state.value("SplitToningShadowHue"), 220)
        XCTAssertEqual(applied.state.crop.rotation, 180)

        // What it is made of, without putting it on the photo.
        let read = await run(
            "const style = photo.styles.get('warm film'); [style.look.settings.Contrast2012, style.look.temperatureShift, 'Exposure2012' in style.look.settings, photo.current.getState().develop.Contrast2012]",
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
        let outcome = await run("photo.current.set({ Contrast2012: 5 });\nreturn { ok: true };")
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, "{\"ok\":true}")
        XCTAssertEqual(outcome.state.value("Contrast2012"), 5)
    }

    func testTopLevelReturnAndThrownSyntaxErrorsNeverRepeatSideEffects() async {
        let body = await run("photo.show(); return 17;")
        XCTAssertEqual(body.returnValue, "17")
        XCTAssertEqual(body.shown.map(\.jpeg), [Data("jpeg-1".utf8)])
        let failed = await run("""
            photo.show();
            photo.current.set({Contrast2012: 10});
            throw new SyntaxError("Return statements are only valid inside functions");
            """)
        XCTAssertEqual(failed.error?.name, "SyntaxError")
        XCTAssertEqual(failed.error?.line, 3)
        XCTAssertEqual(failed.state.value("Contrast2012"), 0)
        XCTAssertEqual(failed.shown.map(\.jpeg), [Data("jpeg-2".utf8)])
        XCTAssertEqual(host.imageRequests.count, 2)
    }

    func testValuesAndExceptionsSurviveTheBridge() async {
        let strings = await run(#"console.log('caffè\0📷'); ['北', '🎞️', null, undefined]"#)
        XCTAssertEqual(strings.logs, ["caffè\0📷"])
        XCTAssertEqual(strings.returnValue, #"["北","🎞️",null,null]"#)
        let circular = await run("const x = {}; x.self = x; x")
        XCTAssertEqual(circular.returnValue, "[object Object]")
        let big = await run("12345678901234567890n")
        XCTAssertEqual(big.returnValue, "12345678901234567890")
        let thrown = await run("throw 'oops'")
        XCTAssertEqual(thrown.error?.message, "oops")
        let long = await run("'x'.repeat(25000)")
        XCTAssertEqual(long.returnValue?.count, ScriptRuntime.maxReturnLength + 1)
        XCTAssertTrue(long.returnValue?.hasSuffix("…") == true)
    }

    func testOpeningOtherPhotosDoesNotShareGlobalsOrKeepHostsAlive() async {
        _ = await run("var id = 'first'")
        let state = EditingState(defaults: info.defaults)
        let request = ScriptRequest(code: "typeof id", state: state, info: info, before: state)
        for _ in 0..<20 {
            var other: FakeHost? = FakeHost()
            weak var released = other
            let second = ScriptRuntime(host: other!)
            let result = await second.run(request)
            XCTAssertEqual(result.returnValue, "\"undefined\"")
            other = nil
            XCTAssertNil(released)
        }
        let original = await run("id")
        XCTAssertEqual(original.returnValue, "\"first\"")
    }

    func testThereIsNothingToReachBesidesPhotoAndConsole() async {
        let outcome = await run(
            """
            [typeof fetch, typeof XMLHttpRequest, typeof require, typeof process, typeof setTimeout, typeof __oscuruNative, typeof importScripts,
             typeof native, typeof std, typeof os, typeof loadScript, typeof performance, typeof atob, typeof btoa].every(t => t === 'undefined')
            """)
        XCTAssertEqual(outcome.returnValue, "true")
        let frozen = await run("photo.current.set = 1; photo.styles.list = 2; [typeof photo.current.set, typeof photo.styles.list]")
        XCTAssertEqual(frozen.returnValue, "[\"function\",\"function\"]")
        let rebound = await run("photo = null; typeof photo.current.set")
        XCTAssertEqual(rebound.returnValue, "\"function\"")
    }

    func testConsoleOutputAndReturnValuesComeBackAsText() async {
        let outcome = await run("console.log('iso', photo.current.getMetadata().iso, { a: [1, 2] }, null); console.warn(new Error('careful')); 'done'")
        XCTAssertEqual(outcome.logs, ["iso 64 {\"a\":[1,2]} null", "Error: careful"])
        XCTAssertEqual(outcome.returnValue, "\"done\"")
        let nothing = await run("photo.current.set({ Contrast2012: 1 });")
        XCTAssertNil(nothing.returnValue)
    }

    // MARK: Stopping

    func testCancellingBeforeExecutionLeavesTheOpenPhotoAlone() async {
        _ = await run("var kept = 42")
        let stopped = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await run("photo.styles.save('unwanted'); kept = 0")
        }.value
        XCTAssertEqual(stopped.error?.name, "Cancelled")
        XCTAssertTrue(host.styleNames().isEmpty)
        let next = await run("kept")
        XCTAssertEqual(next.returnValue, "42")
    }

    func testExcessiveAllocationFailsInTheInterpreter() async {
        let oversized = await run("photo.current.set({Contrast2012: 12}); new ArrayBuffer(128 * 1024 * 1024)")
        XCTAssertNotNil(oversized.error)
        XCTAssertTrue(oversized.changes.isEmpty)
        let next = await run("photo.current.getState().develop.Contrast2012")
        XCTAssertEqual(next.returnValue, "0")
    }

    func testStopDuringANativeCallCannotBeCaughtToCommitTheDraft() async {
        host.onAnalysis = { withUnsafeCurrentTask { $0?.cancel() } }
        let outcome = await Task {
            await run("""
                photo.current.set({ Contrast2012: 10 });
                try { photo.current.getStatistics(); } catch (_) {}
                try { photo.styles.save('Too late'); } catch (_) {}
                42
                """)
        }.value
        XCTAssertEqual(outcome.error?.name, "Cancelled")
        XCTAssertEqual(outcome.state.value("Contrast2012"), 0)
        XCTAssertNil(outcome.returnValue)
        XCTAssertTrue(host.styleNames().isEmpty)
    }

    func testStopInterruptsJavaScriptAndTheNextEditStartsClean() async {
        for loop in ["while (true) {}", "for (;;) { try { for (;;) {} } catch (_) {} }",
                     "const spin = () => Promise.resolve().then(spin); spin()"] {
            let ready = expectation(description: "Running script")
            host.onAnalysis = { ready.fulfill() }
            let task = Task {
                await run("var leftover = 1; photo.current.set({ Contrast2012: 10 }); photo.current.getStatistics();\n" + loop)
            }
            await fulfillment(of: [ready], timeout: 5)
            try? await Task.sleep(for: .milliseconds(30))
            let started = Date()
            task.cancel()
            let stopped = await task.value
            XCTAssertEqual(stopped.error?.name, "Cancelled")
            XCTAssertEqual(stopped.state.value("Contrast2012"), 0)
            XCTAssertLessThan(Date().timeIntervalSince(started), 2)
            let next = await run("photo.current.set({ Contrast2012: 5 }); typeof leftover")
            XCTAssertNil(next.error)
            XCTAssertEqual(next.returnValue, "\"undefined\"")
            XCTAssertEqual(next.state.value("Contrast2012"), 5)
        }
    }

    func testPromiseJobsBelongToTheirOwnDraft() async {
        let ok = await run("Promise.resolve().then(() => photo.current.set({ Contrast2012: 10 }))")
        XCTAssertEqual(ok.state.value("Contrast2012"), 10)
        let failed = await run("Promise.resolve().then(() => photo.current.set({ Contrast2012: 20 })); throw 'skip'")
        XCTAssertEqual(failed.error?.message, "skip")
        XCTAssertEqual(failed.state.value("Contrast2012"), 0)
        let next = await run("photo.current.getState().develop.Contrast2012")
        XCTAssertEqual(next.returnValue, "0")
        XCTAssertTrue(next.changes.isEmpty)
    }

    func testStackOverflowIsAScriptErrorAndSyntaxErrorsPointIntoTheScript() async {
        let recursion = await run("function forever() { return 1 + forever() } forever()")
        XCTAssertNotNil(recursion.error)
        let syntax = await run("const ok = 1;\nconst bad = ;")
        XCTAssertEqual(syntax.error?.name, "SyntaxError")
        XCTAssertEqual(syntax.error?.line, 2)
        let next = await run("21 * 2")
        XCTAssertEqual(next.returnValue, "42")
    }

    func testALongScriptIsNotCutShort() async {
        let outcome = await run("let total = 0; for (let i = 0; i < 3000000; i++) { total += i % 7; } total")
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.returnValue, "8999994")
    }

    func testStopReopenAndContinueReportEachScriptOnce() async throws {
        struct Port: AgentPort {
            let runtime: ScriptRuntime
            let info: PhotoInfo

            func execute(arguments: JSONValue) async -> ToolExecution {
                let state = EditingState(defaults: info.defaults)
                let request = ScriptRequest(code: arguments["code"]!.stringValue!, state: state, info: info, before: state)
                let result = await runtime.run(request)
                return result.execution(from: state, comparison: [
                    LabeledImage(label: "before", jpeg: Data([1])), LabeledImage(label: "after", jpeg: Data([2])),
                ])
            }
        }
        actor Model: ModelClient {
            var requests: [ChatRequest] = []

            func chat(_ request: ChatRequest) throws -> ChatResponse {
                requests.append(request)
                let output: [JSONValue]
                switch requests.count {
                case 1, 2:
                    let code = requests.count == 1
                        ? "photo.current.set({Contrast2012: 99}); photo.current.getStatistics()"
                        : "photo.current.set({Contrast2012: 12}); photo.show(); 42"
                    let arguments = JSONValue.object(["code": .string(code)]).text()
                    output = [["type": "function_call", "name": .string(Prompt.toolName),
                               "call_id": .string("c\(requests.count)"), "arguments": .string(arguments)]]
                default:
                    output = TranscriptEntry.Assistant.said("Done").output
                }
                return ChatResponse(id: "fixture", model: request.model, output: output, usage: nil)
            }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transcript = try Transcript(folder: folder)
        try await transcript.append(.user(.init(text: "Edit", prompt: "Edit")))
        let model = Model()
        let port = Port(runtime: runtime, info: info)
        host.onAnalysis = { withUnsafeCurrentTask { $0?.cancel() } }
        try await Task {
            try await Agent.run(transcript: transcript, client: model, model: "fixture", contextWindow: nil, port: port, onEvent: { _ in })
        }.value
        let reopened = try Transcript(folder: folder)
        let stopped = Conversation(await reopened.entries)
        XCTAssertEqual(stopped.halt, .stopped)
        XCTAssertNil(stopped.state)
        XCTAssertTrue(stopped.canContinue)
        try await reopened.append(.resume(automatic: false))
        try await Agent.run(transcript: reopened, client: model, model: "fixture", contextWindow: nil, port: port, onEvent: { _ in })
        let finished = Conversation(await reopened.entries)
        XCTAssertEqual(finished.state?.value("Contrast2012"), 12)
        XCTAssertEqual(finished.next, .nothing)
        let requests = await model.requests
        XCTAssertEqual(requests.count, 3)
        let input = try XCTUnwrap(requests.last?.input)
        let reports = input.filter { $0["type"] == "function_call_output" }
        XCTAssertEqual(reports.compactMap { $0["call_id"]?.stringValue }, ["c1", "c2"])
        let payloads = reports.compactMap { JSONValue(text: $0["output"]?.stringValue ?? "") }
        XCTAssertEqual(payloads.first?["error"]?["name"], "Cancelled")
        XCTAssertEqual(payloads.first?["applied"], false)
        XCTAssertEqual(payloads.last?["returnValue"], "42")
        XCTAssertEqual(payloads.last?["applied"], true)
        let pictures = input.last?["content"]?.arrayValue?.compactMap { $0["image_url"]?.stringValue }
        XCTAssertEqual(pictures, [Data("jpeg-1".utf8), Data([1]), Data([2])].map { "data:image/jpeg;base64," + $0.base64EncodedString() })
    }
}
