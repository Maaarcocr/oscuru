import Foundation
import XCTest

@testable import OscuruCore

/// Grain, halation and local adjustments: their settings, masks, saved form and what they render as.
final class LocalAdjustmentTests: XCTestCase {
    private let radial: JSONValue = ["area": ["type": "radial", "x": 0.5, "y": 0.4, "width": 0.3, "height": 0.5]]

    private func assertError(_ work: @autoclosure () throws -> Void, contains parts: String..., file: StaticString = #filePath, line: UInt = #line) {
        do {
            try work()
            XCTFail("expected a StateError", file: file, line: line)
        } catch let error as StateError {
            for part in parts { XCTAssertTrue(error.message.contains(part), "\"\(error.message)\" should contain \"\(part)\"", file: file, line: line) }
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    // MARK: Grain and halation

    func testGrainAndHalationStartOffAndAreValidated() throws {
        var state = EditingState()
        XCTAssertEqual(["GrainAmount", "GrainSize", "GrainFrequency"].map(state.value), [0, 25, 50])
        XCTAssertEqual(["HalationAmount", "HalationRadius", "HalationThreshold"].map(state.value), [0, 30, 70])
        try state.set(["GrainAmount": 30, "GrainSize": 60])
        try state.set(["HalationAmount": 20])
        XCTAssertEqual(state.value("GrainAmount"), 30)
        XCTAssertEqual(state.value("GrainFrequency"), 50, "values left out keep theirs")
        XCTAssertEqual(state.value("HalationAmount"), 20)
        assertError(try state.set(["GrainAmount": 120]), contains: "set.GrainAmount must be between 0 and 100")
        assertError(try state.set(["glow": 1]), contains: "set has no setting \"glow\"")
        XCTAssertEqual(state.changes(from: EditingState()).map(\.path), ["develop.GrainAmount", "develop.GrainSize", "develop.HalationAmount"])
        try state.reset(section: "effects", defaults: PhotoDefaults())
        XCTAssertEqual(state, EditingState())
    }

    // MARK: Local adjustments

    func testALocalAdjustmentIsCreatedWithAMaskThenChangedByName() throws {
        var state = EditingState()
        try state.setLocal(name: "pagoda", settings: ["mask": radial, "settings": ["LocalExposure2012": 0.5, "LocalClarity2012": 20]])
        XCTAssertEqual(state.local.count, 1)
        XCTAssertEqual(state.local[0].develop["LocalExposure2012"], 0.5)
        XCTAssertEqual(state.local[0].develop["LocalContrast2012"], 0, "values not given start at 0")
        XCTAssertEqual(state.local[0].mask.area.type, "radial")
        XCTAssertEqual(state.local[0].mask.area.feather, 0.5, "feather defaults to soft")

        // The same name, in any case, changes it: values given replace theirs, the rest stay.
        try state.setLocal(name: "Pagoda ", settings: ["settings": ["LocalExposure2012": 0.3, "LocalDehaze": 15]])
        XCTAssertEqual(state.local.count, 1)
        XCTAssertEqual(state.local[0].develop["LocalExposure2012"], 0.3)
        XCTAssertEqual(state.local[0].develop["LocalClarity2012"], 20)
        XCTAssertEqual(state.local[0].develop["LocalDehaze"], 15)
        XCTAssertEqual(state.local[0].name, "pagoda")

        // A new mask replaces the old one.
        try state.setLocal(name: "pagoda", settings: ["mask": ["area": ["type": "subject"], "luminance": ["from": 0.2, "to": 0.8]]])
        XCTAssertEqual(state.local[0].mask.area.type, "subject")
        XCTAssertEqual(state.local[0].mask.luminance, ValueRange(from: 0.2, to: 0.8, feather: 0.1))
        XCTAssertEqual(state.local[0].develop["LocalClarity2012"], 20)

        XCTAssertEqual(try state.localAdjustment(named: "PAGODA").name, "pagoda")
        try state.removeLocal(name: "pagoda")
        XCTAssertTrue(state.local.isEmpty)
    }

    func testLocalAdjustmentMistakesAreExplained() throws {
        var state = EditingState()
        assertError(try state.setLocal(name: "sky", settings: ["settings": ["LocalExposure2012": -0.5]]), contains: "does not exist yet, so it needs a mask")
        assertError(try state.setLocal(name: "", settings: ["mask": radial]), contains: "needs a name")
        assertError(try state.setLocal(name: "sky", settings: ["mask": radial, "settings": ["LocalExposure2012": 9]]), contains: "settings.LocalExposure2012 must be between -4 and 4")
        assertError(try state.setLocal(name: "sky", settings: ["mask": radial, "brush": 1]), contains: "has no setting \"brush\"")
        assertError(try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "cloud"]]]), contains: "area.type must be one of", "\"radial\"", "got \"cloud\"")
        assertError(try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "radial", "x": 0.5]]]), contains: "needs x, y, width and height")
        assertError(
            try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "linear", "from": [0.5, 0.2], "to": [0.5, 0.2]]]]),
            contains: "at least 0.01 apart")
        assertError(try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "linear", "from": [0.5], "to": [0.5, 0.2]]]]), contains: "from must be an [x, y] point")
        assertError(try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "frame"], "luminance": ["from": 0.6, "to": 0.4]]]), contains: "luminance.to must be above from")
        assertError(try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "frame"], "color": ["hue": 400]]]), contains: "color.hue must be between 0 and 360")
        assertError(try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "subject", "x": 0.5]]]), contains: "has no setting \"x\"")
        assertError(try state.removeLocal(name: "sky"), contains: "no local adjustment named", "Existing: none")
        XCTAssertTrue(state.local.isEmpty, "nothing half-made is left behind")

        for index in 0..<50 { try state.setLocal(name: .string("area \(index)"), settings: ["mask": radial]) }
        XCTAssertEqual(state.local.count, 50, "a photo takes as many local adjustments as it needs")
    }

    func testMasksComeBackAsTheyWereGiven() throws {
        var state = EditingState()
        try state.setLocal(
            name: "sky",
            settings: [
                "mask": ["area": ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.45]], "color": ["hue": 215, "range": 80], "invert": false],
                "settings": ["LocalExposure2012": -0.4, "LocalSaturation": 10],
            ])
        try state.setLocal(name: "edges", settings: ["mask": ["area": ["type": "radial", "x": 0.5, "y": 0.5, "width": 0.9, "height": 0.9, "angle": 10, "feather": 0.8], "invert": true]])
        let json = state.json["local"]?.arrayValue ?? []
        XCTAssertEqual(json.count, 2)
        XCTAssertEqual(json[0]["name"], "sky")
        XCTAssertEqual(json[0]["mask"]?["area"], ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.45]])
        XCTAssertEqual(json[0]["mask"]?["color"], ["hue": 215, "range": 80])
        XCTAssertNil(json[0]["mask"]?["luminance"])
        XCTAssertEqual(json[1]["mask"]?["invert"], true)
        XCTAssertEqual(json[1]["mask"]?["area"]?["angle"], 10)

        // Through the script-facing JSON and through a saved document, the state is unchanged.
        XCTAssertEqual(try EditingState(json: state.json), state)
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(EditingState.self, from: data), state)
        XCTAssertEqual(state.changes(from: EditingState()).map(\.path), ["local"])
        try state.reset(section: "local", defaults: PhotoDefaults())
        XCTAssertTrue(state.local.isEmpty)
    }

    func testColourToolsInsideAMaskAreSetLikeTheGlobalOnesAndKept() throws {
        var state = EditingState()
        let skin: JSONValue = ["area": ["type": "people"], "color": ["hue": 25, "range": 50]]
        try state.setLocal(name: "skin", settings: ["mask": skin])
        XCTAssertTrue(state.local[0].colorIsIdentity)
        let plain = state.local[0].json
        XCTAssertEqual(plain["settings"], [:], "only what changes is shown")

        try state.setLocal(
            name: "skin",
            settings: [
                "settings": [
                    "LocalHue": -5, "LocalUniformity": 40,
                    "ToneCurvePV2012": [[0, 10], [128, 133], [255, 255]], "ToneCurvePV2012Blue": [[255, 230], [0, 0]],
                    "SaturationAdjustmentOrange": -10, "HueAdjustmentRed": 12,
                    "SplitToningHighlightHue": 45, "SplitToningHighlightSaturation": 8, "ColorGradeBlending": 70,
                ],
            ])
        try state.setLocal(name: "skin", settings: ["settings": ["LuminanceAdjustmentOrange": 6, "SplitToningHighlightSaturation": 5]])
        let local = state.local[0]
        XCTAssertEqual(local.develop["LocalUniformity"], 40)
        XCTAssertEqual(local.develop.curve("ToneCurvePV2012Blue"), [[0, 0], [255, 230]], "points are sorted")
        XCTAssertEqual(local.develop.curve("ToneCurvePV2012Red"), DevelopSpecs.identityCurve)
        XCTAssertEqual(local.develop["SaturationAdjustmentOrange"], -10, "values left out keep theirs")
        XCTAssertEqual(local.develop["LuminanceAdjustmentOrange"], 6)
        XCTAssertEqual(local.develop["SplitToningHighlightSaturation"], 5)
        XCTAssertEqual(local.develop["ColorGradeBlending"], 70)
        XCTAssertFalse(local.colorIsIdentity)

        let json = local.json
        XCTAssertEqual(
            json["settings"]?.objectValue?.keys.sorted(),
            ["ColorGradeBlending", "HueAdjustmentRed", "LocalHue", "LocalUniformity", "LuminanceAdjustmentOrange", "SaturationAdjustmentOrange", "SplitToningHighlightHue", "SplitToningHighlightSaturation", "ToneCurvePV2012", "ToneCurvePV2012Blue"],
            "only what changes")
        XCTAssertEqual(try EditingState(json: state.json), state)
        XCTAssertEqual(try JSONDecoder().decode(EditingState.self, from: JSONEncoder().encode(state)), state)

        // A photo saved before Oscuru used Camera Raw's names opens with them.
        let old: JSONValue = [
            "local": [["name": "sky", "mask": ["area": ["type": "frame"]], "adjust": ["exposureEV": -0.5, "contrast": 0], "hsl": ["blue": ["saturation": -20]], "curves": ["rgb": [[0, 0.1], [1, 1]]]]],
        ]
        let reopened = try EditingState(json: old).local[0]
        XCTAssertEqual(reopened.develop["LocalExposure2012"], -0.5)
        XCTAssertEqual(reopened.develop["SaturationAdjustmentBlue"], -20)
        XCTAssertEqual(reopened.develop.curve("ToneCurvePV2012"), [[0, 25.5], [255, 255]])
    }

    func testLocalColourMistakesAreExplained() throws {
        var state = EditingState()
        let frame: JSONValue = ["area": ["type": "frame"]]
        assertError(try state.setLocal(name: "a", settings: ["mask": frame, "settings": ["HueAdjustmentPink": 10]]), contains: "settings has no setting \"HueAdjustmentPink\"")
        assertError(try state.setLocal(name: "a", settings: ["mask": frame, "settings": ["HueAdjustmentRed": 200]]), contains: "settings.HueAdjustmentRed must be between -100 and 100")
        assertError(try state.setLocal(name: "a", settings: ["mask": frame, "settings": ["ToneCurvePV2012": [[0, 0]]]]), contains: "ToneCurvePV2012 needs at least 2 points")
        assertError(try state.setLocal(name: "a", settings: ["mask": frame, "settings": ["SplitToningShadowSaturation": 200]]), contains: "SplitToningShadowSaturation must be between 0 and 100")
        assertError(try state.setLocal(name: "a", settings: ["mask": frame, "settings": ["Exposure2012": 1]]), contains: "settings has no setting \"Exposure2012\"")
        assertError(try state.setLocal(name: "a", settings: ["mask": frame, "settings": ["LocalHue": 200]]), contains: "settings.LocalHue must be between -180 and 180")
        assertError(try state.setLocal(name: "a", settings: ["mask": frame, "settings": ["LocalUniformity": 30]]), contains: "needs one: mask.color")
        XCTAssertTrue(state.local.isEmpty, "nothing half-made is left behind")
        // A colour range given later makes uniformity possible; taking it away again is refused.
        try state.setLocal(name: "a", settings: ["mask": ["area": ["type": "frame"], "color": ["hue": 25]], "settings": ["LocalUniformity": 30]])
        assertError(try state.setLocal(name: "a", settings: ["mask": frame]), contains: "needs one: mask.color")
        XCTAssertNotNil(state.local[0].mask.color)
    }

    func testMasksJoinCutAndDrawByHand() throws {
        var state = EditingState()
        // Tap the tower, join its spire, cut the tree in front out with a brush, snap to the edges.
        try state.setLocal(
            name: "tower",
            settings: [
                "mask": [
                    "area": [
                        ["type": "object", "points": [[0.72, 0.36], [0.71, 0.08]], "exclude": [[0.48, 0.31]]],
                        ["type": "outline", "points": [[0.7, 0.0], [0.73, 0.0], [0.73, 0.12], [0.7, 0.12]]],
                    ],
                    "subtract": ["type": "brush", "strokes": [[[0.6, 0.5], [0.62, 0.55]], [[0.5, 0.4]]], "size": 0.02],
                    "intersect": [["type": "frame"]],
                    "luminance": ["from": 0, "to": 0.6], "measure": "original", "grow": 0.002, "refine": 0.5,
                ],
                "settings": ["LocalDehaze": 20],
            ])
        let mask = try state.localAdjustment(named: "tower").mask
        XCTAssertEqual(mask.areas.map(\.type), ["object", "outline"])
        XCTAssertEqual(mask.area.exclude, [[0.48, 0.31]])
        XCTAssertEqual(mask.subtract.first?.strokes.count, 2)
        XCTAssertEqual(mask.subtract.first?.feather ?? 0, 0.005, accuracy: 1e-9, "a brush's edge is a quarter of its size unless given")
        XCTAssertEqual(mask.add.first?.feather ?? 0, 0.003, accuracy: 1e-9)
        XCTAssertEqual(mask.measure, "original")
        XCTAssertEqual(mask.refine, 0.5)
        // It reads back the way scripts write it, and saves and opens unchanged.
        let json = state.json["local"]?.arrayValue?.first?["mask"]
        XCTAssertEqual(json?["area"]?.arrayValue?.count, 2)
        XCTAssertEqual(json?["subtract"]?.arrayValue?.first?["type"], "brush")
        XCTAssertEqual(try EditingState(json: state.json), state)
        XCTAssertEqual(try JSONDecoder().decode(EditingState.self, from: JSONEncoder().encode(state)), state)

        // Mistakes say what to do.
        func set(_ mask: JSONValue) throws { try state.setLocal(name: "x", settings: ["mask": mask]) }
        assertError(try set(["area": ["type": "object"]]), contains: "points must be a list of 1 to 13")
        assertError(try set(["area": ["type": "object", "points": [[1.2, 0.5]]]]), contains: "points[0][0]")
        assertError(try set(["area": ["type": "outline", "points": [[0, 0], [1, 1]]]]), contains: "3 or more")
        assertError(try set(["area": ["type": "brush", "strokes": []]]), contains: "one or more strokes")
        assertError(try set(["area": .array([])]), contains: "at least one area")
        assertError(try set(["area": ["type": "frame"], "measure": "before"]), contains: "\"current\" or \"original\"")
        assertError(try set(["area": ["type": "frame"], "grow": 0.2]), contains: "grow")
    }

    func testSnappingMovesAMasksEdgeOntoThePhotosEdge() {
        // A photo dark on the left and bright from x = 210; a soft mask rising from x = 180 to 220.
        let width = 400
        let height = 20
        var guide = [Float](repeating: 0, count: width * height)
        var mask = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                guide[y * width + x] = x < 210 ? 0.1 : 0.9
                mask[y * width + x] = Float(min(1, max(0, Double(x - 180) / 40)))
            }
        }
        let snapped = EdgeSnap.snap(mask: mask, guide: guide, width: width, height: height, strength: 0.6)
        func at(_ values: [Float], _ x: Int) -> Float { values[10 * width + x] }
        // The step now happens at the photo's edge, not spread across the ramp.
        XCTAssertGreaterThan(at(snapped, 212) - at(snapped, 207), 0.25)
        XCTAssertLessThan(at(mask, 212) - at(mask, 207), 0.15)
        // Far from it nothing changes.
        XCTAssertEqual(at(snapped, 20), 0, accuracy: 0.01)
        XCTAssertEqual(at(snapped, 380), 1, accuracy: 0.01)
        // Where the photo is flat, a guided filter keeps a flat mask flat.
        let flat = EdgeSnap.guided(mask: [Float](repeating: 0.3, count: 100), guide: [Float](repeating: 0.5, count: 100), width: 10, height: 10, radius: 2, epsilon: 0.001)
        for value in flat { XCTAssertEqual(value, 0.3, accuracy: 1e-4) }
    }

    // MARK: Filters

    func testALookCarriesGrainHalationAndMasksThatFitAnyPhoto() throws {
        var state = EditingState()
        try state.set(["GrainAmount": 25])
        try state.set(["HalationAmount": 15])
        try state.setLocal(name: "vignette", settings: ["mask": radial, "settings": ["LocalExposure2012": 0.5]])
        try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.4]]], "settings": ["LocalDehaze": 20]])
        try state.setLocal(name: "pagoda", settings: ["mask": ["area": ["type": "object", "points": [[0.4, 0.5]]]], "settings": ["LocalExposure2012": 0.3]])
        try state.setLocal(name: "him", settings: ["mask": ["area": ["type": "subject"], "subtract": [["type": "brush", "strokes": [[[0.2, 0.2]]]]]], "settings": ["LocalExposure2012": 0.2]])
        let look = Look(state: state, defaults: PhotoDefaults())
        XCTAssertEqual(look.local.map(\.name), ["vignette", "sky"], "masks drawn on one photo stay with it")

        var other = EditingState()
        try other.setLocal(name: "sky", settings: ["mask": radial, "settings": ["LocalExposure2012": -1]])
        try other.setLocal(name: "face", settings: ["mask": radial, "settings": ["LocalExposure2012": 0.4]])
        let applied = look.applied(to: other, defaults: PhotoDefaults())
        XCTAssertEqual(applied.value("GrainAmount"), 25)
        XCTAssertEqual(applied.value("HalationAmount"), 15)
        XCTAssertEqual(applied.local.map(\.name), ["sky", "face", "vignette"])
        XCTAssertEqual(applied.local[0].develop["LocalDehaze"], 20, "the look's replaces one of the same name")
        XCTAssertEqual(applied.local[0].develop["LocalExposure2012"], 0)

        // Saved and read back.
        let data = try JSONEncoder().encode(look)
        XCTAssertEqual(try JSONDecoder().decode(Look.self, from: data), look)
    }

    // MARK: Pipeline

    func testLocalWhitesBlacksAndAColourWash() throws {
        var state = EditingState()
        try state.setLocal(name: "wash", settings: ["mask": radial, "settings": ["LocalWhites2012": 50, "LocalBlacks2012": -50, "LocalToningHue": 30, "LocalToningSaturation": 60]])
        let adjustment = state.local[0]
        let tone = ColorPipeline.localTone(adjustment.develop)
        XCTAssertGreaterThan(tone(0.85), 0.85, "whites brighten the bright tones")
        XCTAssertLessThan(tone(0.1), 0.1, "blacks deepen the dark ones")
        XCTAssertNotNil(ColorPipeline.localToneTable(adjustment.develop))
        let color = try XCTUnwrap(ColorPipeline.localColor(adjustment))
        var (r, g, b) = (0.5, 0.5, 0.5)
        color(&r, &g, &b)
        XCTAssertGreaterThan(r, b, "a grey takes on the orange wash")
        XCTAssertEqual(ColorPipeline.luma(r, g, b), 0.5, accuracy: 0.02, "keeping its brightness")
        let pass = try XCTUnwrap(RenderRecipe(state: state, defaults: PhotoDefaults()).local.first)
        XCTAssertFalse(pass.cube.isEmpty)
    }


    func testLocalToneChangesNothingAtZeroAndNeverReversesTones() throws {
        let none = ColorPipeline.localTone(.local)
        for step in 0...100 {
            let x = Double(step) / 100
            XCTAssertEqual(none(x), x, accuracy: 1e-9)
        }
        XCTAssertNil(ColorPipeline.localToneTable(try localSettings(["LocalSaturation": 30, "LocalClarity2012": 20])), "no tone change, no table")

        let extremes: [JSONValue] = [
            ["LocalExposure2012": 4, "LocalContrast2012": 100, "LocalHighlights2012": 100, "LocalShadows2012": 100, "LocalDehaze": 100],
            ["LocalExposure2012": -4, "LocalContrast2012": -100, "LocalHighlights2012": -100, "LocalShadows2012": -100, "LocalDehaze": -100],
            ["LocalExposure2012": 1.5, "LocalHighlights2012": -100, "LocalShadows2012": 100],
        ]
        for adjust in extremes {
            let tone = ColorPipeline.localTone(try localSettings(adjust))
            var previous = -1.0
            for step in 0...1000 {
                let y = tone(Double(step) / 1000)
                XCTAssertGreaterThanOrEqual(y, previous - 1e-9, "\(adjust) reverses tones")
                previous = y
            }
        }
    }

    func testLocalExposureWorksInLightAndKeepsWhiteAtWhite() throws {
        let brighter = ColorPipeline.localTone(try localSettings(["LocalExposure2012": 1]))
        let darker = ColorPipeline.localTone(try localSettings(["LocalExposure2012": -1]))
        let dark = ColorPipeline.encode(0.02)
        XCTAssertEqual(ColorPipeline.decode(brighter(dark)), 0.04, accuracy: 0.002, "a stop up doubles dark light")
        XCTAssertEqual(ColorPipeline.decode(darker(ColorPipeline.encode(0.4))), 0.2, accuracy: 0.002, "a stop down halves light")
        XCTAssertEqual(brighter(1), 1, accuracy: 1e-9, "white stays white instead of clipping")
        XCTAssertGreaterThan(brighter(0.5), 0.6)
    }

    func testWhiteBalanceGainsWarmOrCoolWithoutChangingBrightness() {
        XCTAssertEqual(ColorPipeline.whiteBalanceGains(temperature: 0, tint: 0), [1, 1, 1])
        for (temperature, tint) in [(60.0, 0.0), (-100.0, 40.0), (0.0, -100.0)] {
            let gains = ColorPipeline.whiteBalanceGains(temperature: temperature, tint: tint)
            XCTAssertEqual(0.2126 * gains[0] + 0.7152 * gains[1] + 0.0722 * gains[2], 1, accuracy: 1e-9)
        }
        let warm = ColorPipeline.whiteBalanceGains(temperature: 60, tint: 0)
        XCTAssertGreaterThan(warm[0], warm[2])
        let magenta = ColorPipeline.whiteBalanceGains(temperature: 0, tint: 60)
        XCTAssertLessThan(magenta[1], magenta[0])
    }

    func testRangesKeepTheTonesAndColoursAsked() {
        let mids = ValueRange(from: 0.3, to: 0.7, feather: 0.05)
        XCTAssertEqual(ColorPipeline.rangeWeight(0.5, 0.5, 0.5, luminance: mids, color: nil), 1, accuracy: 1e-9)
        XCTAssertEqual(ColorPipeline.rangeWeight(0.1, 0.1, 0.1, luminance: mids, color: nil), 0, accuracy: 1e-9)
        XCTAssertEqual(ColorPipeline.rangeWeight(0.95, 0.95, 0.95, luminance: mids, color: nil), 0, accuracy: 1e-9)
        let shadows = ValueRange(from: 0, to: 0.3, feather: 0.05)
        XCTAssertEqual(ColorPipeline.rangeWeight(0, 0, 0, luminance: shadows, color: nil), 1, "a range from 0 keeps black fully")

        let reds = HueRange(hue: 0, range: 60)
        XCTAssertEqual(ColorPipeline.rangeWeight(0.8, 0.1, 0.1, luminance: nil, color: reds), 1, accuracy: 1e-9)
        XCTAssertEqual(ColorPipeline.rangeWeight(0.8, 0.1, 0.15, luminance: nil, color: reds), 1, accuracy: 1e-9, "the wheel wraps round at red")
        XCTAssertEqual(ColorPipeline.rangeWeight(0.1, 0.8, 0.1, luminance: nil, color: reds), 0, accuracy: 1e-9)
        XCTAssertEqual(ColorPipeline.rangeWeight(0.5, 0.5, 0.5, luminance: nil, color: reds), 0, accuracy: 1e-9, "greys have no hue")

        XCTAssertNil(ColorPipeline.rangeMaskCube(luminance: nil, color: nil))
        let cube = ColorPipeline.rangeMaskCube(luminance: mids, color: nil, size: 9)
        XCTAssertEqual(cube?.count, 9 * 9 * 9 * 4)
        XCTAssertEqual(cube?[0], 0, "black is outside the midtones")
    }

    func testDepthRangesKeepTheFarPartOnAScaleFromNearestToFarthest() throws {
        var state = EditingState()
        try state.setLocal(name: "haze", settings: ["mask": ["area": ["type": "frame"], "depth": ["from": 0.6, "to": 1]]])
        let mask = state.local[0].mask
        XCTAssertEqual(mask.depth, ValueRange(from: 0.6, to: 1, feather: 0.1))
        XCTAssertEqual(try JSONDecoder().decode(Mask.self, from: JSONEncoder().encode(mask)), mask)
        XCTAssertEqual(mask.json["depth"], ["from": 0.6, "to": 1, "feather": 0.1])
        assertError(
            try state.setLocal(name: "haze", settings: ["mask": ["area": ["type": "frame"], "depth": ["from": 0.6]]]), contains: "mask.depth needs from and to")

        // The model's output grows the nearer something is; the map runs from nearest (0) to farthest (1),
        // and a stray pixel beyond the rest does not squeeze the scale.
        var inverse = (0..<100).map { Float($0) }
        inverse[99] = 10_000
        let map = DepthMap(inverseDepth: inverse, width: 10, height: 10)
        XCTAssertEqual(map.values[98], 0, "the nearest")
        XCTAssertEqual(map.values[99], 0, "beyond the nearest is clipped")
        XCTAssertEqual(map.values[0], 1, "the farthest")
        XCTAssertEqual(map.values[50], 0.5, accuracy: 0.02)
        let far = map.greys(in: ValueRange(from: 0.6, to: 1, feather: 0.05))
        XCTAssertEqual(far[0], 255, "the far part is kept")
        XCTAssertEqual(far[90], 0, "the near part is not")
        XCTAssertEqual(map.greys(in: nil)[0], 255, "without a band, the distances themselves")
        XCTAssertEqual(DepthMap(inverseDepth: [Float](repeating: 3, count: 4), width: 2, height: 2).values, [0.5, 0.5, 0.5, 0.5])
    }

    func testLocalColourTurnsAndEvensHuesKeepingBrightness() throws {
        func adjustment(_ adjust: JSONValue, color: HueRange? = nil) throws -> LocalAdjustment {
            var local = LocalAdjustment(name: "a", mask: try Mask.parse("mask", ["area": ["type": "frame"]]))
            local.mask.color = color
            try local.develop.set(adjust, path: "test")
            return local
        }
        XCTAssertNil(ColorPipeline.localColor(try adjustment([:])), "no colour change, no table")
        XCTAssertNil(ColorPipeline.localColorCube(try adjustment(["LocalExposure2012": 1, "LocalSaturation": 20])))
        XCTAssertNil(ColorPipeline.localColor(try adjustment(["LocalUniformity": 50])), "uniformity needs a centre")

        func run(_ local: LocalAdjustment, _ input: (Double, Double, Double)) throws -> (Double, Double, Double) {
            let color = try XCTUnwrap(ColorPipeline.localColor(local))
            var (r, g, b) = input
            color(&r, &g, &b)
            return (r, g, b)
        }
        func hue(_ c: (Double, Double, Double)) -> Double {
            let high = max(c.0, c.1, c.2)
            return ColorPipeline.hue(c.0, c.1, c.2, max: high, chroma: high - min(c.0, c.1, c.2))
        }
        let red = (0.7, 0.2, 0.2)
        let turned = try run(try adjustment(["LocalHue": 60]), red)
        XCTAssertEqual(hue(turned), 60, accuracy: 0.5, "red turned 60° is yellow")
        XCTAssertEqual(ColorPipeline.luma(turned.0, turned.1, turned.2), ColorPipeline.luma(red.0, red.1, red.2), accuracy: 1e-6, "as bright as before")
        let grey = try run(try adjustment(["LocalHue": 90]), (0.5, 0.5, 0.5))
        XCTAssertEqual(grey.0, 0.5, accuracy: 1e-9, "greys have no hue to turn")

        // Skin-coloured patches 15° either side of 25° come together.
        let skin = HueRange(hue: 25, range: 60)
        let even = try adjustment(["LocalUniformity": 100], color: skin)
        let half = try adjustment(["LocalUniformity": 50], color: skin)
        for patch in [(0.75, 0.42, 0.35), (0.75, 0.58, 0.4)] {
            let before = hue(patch)
            XCTAssertEqual(hue(try run(even, patch)), 25, accuracy: 1, "fully even: every hue at the centre")
            XCTAssertEqual(abs(hue(try run(half, patch)) - 25), abs(before - 25) / 2, accuracy: 1, "half way there")
        }
        // Across the red end of the wheel it goes the short way round.
        let reds = try adjustment(["LocalUniformity": 100], color: HueRange(hue: 5, range: 60))
        XCTAssertEqual(hue(try run(reds, (0.7, 0.2, 0.3))), 5, accuracy: 1)

        // HSL and grading inside a mask work as the photo's own do.
        let hsl = try adjustment(["SaturationAdjustmentBlue": -100])
        var global = EditingState()
        try global.set(["SaturationAdjustmentBlue": -100])
        let sky = (0.2, 0.35, 0.8)
        let local = try run(hsl, sky)
        let whole = ColorPipeline.apply(global, to: sky)
        XCTAssertEqual(local.0, whole.0, accuracy: 1e-9)
        XCTAssertEqual(local.2, whole.2, accuracy: 1e-9)
        XCTAssertEqual(ColorPipeline.localColorCube(hsl, size: 5)?.count, 5 * 5 * 5 * 4)
    }

    func testLocalCurvesFollowTheLocalTone() throws {
        let lift: JSONValue = ["ToneCurvePV2012": [[0, 25.5], [255, 255]], "ToneCurvePV2012Blue": [[0, 0], [127.5, 102], [255, 255]]]
        let table = ColorPipeline.localToneTable(try localSettings(lift), size: 11)
        XCTAssertNotNil(table, "curves alone make a table")
        XCTAssertEqual(Double(table?[0] ?? 0), 0.1, accuracy: 1e-6, "black lifted in red")
        XCTAssertLessThan(table?[5 * 3 + 2] ?? 1, table?[5 * 3] ?? 0, "blue below red in the middle")
        XCTAssertNil(ColorPipeline.localToneTable(.local))
        var darkerSettings = try localSettings(lift)
        try darkerSettings.set(["LocalExposure2012": -1], path: "test")
        let darker = ColorPipeline.localToneTable(darkerSettings, size: 11)
        XCTAssertLessThan(darker?[5 * 3] ?? 1, table?[5 * 3] ?? 0, "the curves come after the area's own tone")
    }

    func testRecipeCarriesOnlyWhatIsSwitchedOn() throws {
        XCTAssertNil(RenderRecipe(state: EditingState(), defaults: PhotoDefaults()).grain)
        var state = EditingState()
        try state.set(["GrainAmount": 50, "GrainSize": 100])
        try state.set(["HalationAmount": 40, "HalationThreshold": 100])
        try state.setLocal(name: "nothing yet", settings: ["mask": radial])
        try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "frame"], "luminance": ["from": 0.6, "to": 1]], "settings": ["LocalExposure2012": -0.5, "LocalTemperature": -20]])
        let recipe = RenderRecipe(state: state, defaults: PhotoDefaults())
        XCTAssertEqual(recipe.grain?.strength ?? 0, 0.06, accuracy: 1e-9)
        XCTAssertEqual(recipe.grain?.size ?? 0, 0.00275, accuracy: 1e-9)
        XCTAssertEqual(recipe.halation?.threshold ?? 0, ColorPipeline.decode(0.95), accuracy: 1e-9)
        XCTAssertEqual(recipe.local.count, 1, "a local adjustment that changes nothing is not rendered")
        let pass = recipe.local[0]
        XCTAssertEqual(pass.toneTableSize, ColorPipeline.toneTableSize)
        XCTAssertNotNil(pass.gains)
        XCTAssertEqual(pass.saturation, 1)
        XCTAssertEqual(pass.mask.luminance?.from, 0.6)
        XCTAssertTrue(pass.cube.isEmpty, "no colour change, no cube")

        try state.setLocal(name: "nothing yet", settings: ["settings": ["SaturationAdjustmentGreen": -30]])
        let colour = RenderRecipe(state: state, defaults: PhotoDefaults()).local
        XCTAssertEqual(colour.count, 2, "colour alone is something to render")
        XCTAssertEqual(colour[0].cubeSize, ColorPipeline.cubeSize)
        XCTAssertEqual(colour[0].cube.count, ColorPipeline.cubeSize * ColorPipeline.cubeSize * ColorPipeline.cubeSize * 4 * 4)
        XCTAssertTrue(colour[0].toneTable.isEmpty)
    }
}
