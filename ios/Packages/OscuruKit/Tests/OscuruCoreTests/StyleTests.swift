import Foundation
import XCTest

@testable import OscuruCore

final class FilterTests: XCTestCase {
    private let sourceDefaults = PhotoDefaults(temperature: 5200, tint: 8, sharpening: 40, noiseReduction: 50, colorNoiseReduction: 50)
    private let targetDefaults = PhotoDefaults(temperature: 3400, tint: -12, sharpening: 20, noiseReduction: 10, colorNoiseReduction: 30)

    /// An edit made on the source photo: warmer, with tone, curve, colour and grading changes, a crop and detail settings.
    private func sourceEdit() throws -> EditingState {
        try edited(EditingState(defaults: sourceDefaults)) { state in
            try state.set(["Temperature": 5700, "Tint": 3, "Exposure2012": 0.4, "Contrast2012": 15, "Vibrance": -5, "PostCropVignetteAmount": -20])
            try state.set(["ToneCurvePV2012": [[0, 7.65], [127.5, 132.6], [255, 249.9]]])
            try state.set(["SaturationAdjustmentBlue": -8, "LuminanceAdjustmentBlue": -5])
            try state.set(["SplitToningShadowHue": 220, "SplitToningShadowSaturation": 10])
            try state.set(["SplitToningBalance": 20])
            try state.set(["Sharpness": 70, "LuminanceSmoothing": 0])
            try state.setCrop(["x": 0.1, "width": 0.8, "angle": 2, "rotation": 90])
        }
    }

    private func makeLook() throws -> Look {
        Look(state: try sourceEdit(), defaults: sourceDefaults)
    }

    // MARK: Look

    func testALookCarriesWhiteBalanceAsAShiftFromAsShot() throws {
        let look = try makeLook()
        let source = try sourceEdit()
        XCTAssertEqual(look.temperatureShift, 500)
        XCTAssertEqual(look.tintShift, -5)
        XCTAssertNil(look.settings["Temperature"], "the absolute white balance is not part of a look")
        XCTAssertNil(look.settings["Tint"])
        XCTAssertNil(look.settings["Exposure2012"], "nor is exposure: each photo needs its own")
        XCTAssertNil(look.settings["Sharpness"], "nor detail")
        XCTAssertEqual(look.settings["Contrast2012"], 15)
        XCTAssertEqual(look.settings["ToneCurvePV2012"], source.develop.json["ToneCurvePV2012"])
        XCTAssertEqual(look.settings["SaturationAdjustmentBlue"], -8)
        XCTAssertEqual(look.settings["SplitToningShadowSaturation"], 10)
        XCTAssertEqual(look.settings.count, (source.develop.json.objectValue?.count ?? 0) - Look.ownSettings.count)
    }

    func testALookOfAnUntouchedPhotoHasNoShift() {
        let look = Look(state: EditingState(defaults: sourceDefaults), defaults: sourceDefaults)
        XCTAssertEqual(look.temperatureShift, 0)
        XCTAssertEqual(look.tintShift, 0)
    }

    func testApplyingALookLeavesTheTargetsCropAndDetailAlone() throws {
        let target = try edited(EditingState(defaults: targetDefaults)) { state in
            try state.setCrop(["y": 0.2, "height": 0.6, "flipHorizontal": true])
            try state.set(["Sharpness": 35])
        }
        let result = try makeLook().applied(to: target, defaults: targetDefaults)
        XCTAssertEqual(result.crop, target.crop)
        XCTAssertEqual(result.value("Sharpness"), 35)
        XCTAssertEqual(result.value("LuminanceSmoothing"), 10)
        XCTAssertEqual(result.value("ColorNoiseReduction"), 30)
        XCTAssertNotEqual(result.crop, try sourceEdit().crop)
    }

    func testApplyingALookReplacesToneAndColourSettings() throws {
        let source = try sourceEdit()
        // The target has edits of its own, which the look replaces rather than merges with.
        let target = try edited(EditingState(defaults: targetDefaults)) { state in
            try state.set(["Exposure2012": -1, "Saturation": 30, "Clarity2012": 20])
            try state.set(["ToneCurvePV2012Red": [[0, 25.5], [255, 255]]])
            try state.set(["HueAdjustmentGreen": 20])
            try state.set(["SplitToningHighlightHue": 40, "SplitToningHighlightSaturation": 30])
        }
        let result = try makeLook().applied(to: target, defaults: targetDefaults)
        for spec in DevelopSpecs.global where !Look.ownSettings.contains(spec.name) {
            XCTAssertEqual(result.value(spec.name), source.value(spec.name), spec.name)
        }
        XCTAssertEqual(result.value("Exposure2012"), -1, "the photo keeps its own exposure")
        XCTAssertEqual(result.value("Saturation"), 0)
        XCTAssertEqual(result.value("Clarity2012"), 0)
        XCTAssertEqual(result.develop.curves, source.develop.curves)
    }

    func testApplyingALookShiftsTheTargetsOwnWhiteBalance() throws {
        let result = try makeLook().applied(to: EditingState(defaults: targetDefaults), defaults: targetDefaults)
        XCTAssertEqual(result.value("Temperature"), 3900, "500 K warmer than this photo's as-shot 3400 K")
        XCTAssertEqual(result.value("Tint"), -17)
    }

    func testTheShiftIsMeasuredFromAsShotNotFromTheTargetsCurrentWhiteBalance() throws {
        let target = try edited(EditingState(defaults: targetDefaults)) { try $0.set(["Temperature": 9000, "Tint": 50]) }
        let result = try makeLook().applied(to: target, defaults: targetDefaults)
        XCTAssertEqual(result.value("Temperature"), 3900)
        XCTAssertEqual(result.value("Tint"), -17)
    }

    func testApplyingALookToItsOwnPhotoGivesTheSameLookBack() throws {
        let source = try sourceEdit()
        let result = try makeLook().applied(to: EditingState(defaults: sourceDefaults), defaults: sourceDefaults)
        XCTAssertEqual(Look(state: result, defaults: sourceDefaults).settings, Look(state: source, defaults: sourceDefaults).settings)
        XCTAssertEqual(result.value("Exposure2012"), 0, "but not its exposure, which is each photo's own")
        XCTAssertEqual(Look(state: result, defaults: sourceDefaults), try makeLook())
    }

    func testTheShiftedWhiteBalanceIsClampedToItsRange() throws {
        let warm = try edited(EditingState(defaults: PhotoDefaults(temperature: 3000, tint: -100))) { try $0.set(["Temperature": 49000, "Tint": 150]) }
        let warmLook = Look(state: warm, defaults: PhotoDefaults(temperature: 3000, tint: -100))
        XCTAssertEqual(warmLook.temperatureShift, 46000)
        XCTAssertEqual(warmLook.tintShift, 250)
        let hot = PhotoDefaults(temperature: 10000, tint: 20)
        let warmed = warmLook.applied(to: EditingState(defaults: hot), defaults: hot)
        XCTAssertEqual(warmed.value("Temperature"), 50000)
        XCTAssertEqual(warmed.value("Tint"), 150)

        let cool = try edited(EditingState(defaults: PhotoDefaults(temperature: 20000, tint: 100))) { try $0.set(["Temperature": 2500, "Tint": -150]) }
        let coolLook = Look(state: cool, defaults: PhotoDefaults(temperature: 20000, tint: 100))
        let cold = PhotoDefaults(temperature: 4000, tint: -20)
        let cooled = coolLook.applied(to: EditingState(defaults: cold), defaults: cold)
        XCTAssertEqual(cooled.value("Temperature"), 2000)
        XCTAssertEqual(cooled.value("Tint"), -150)
    }

    func testALookWithMissingOrOutOfRangeSettingsStillGivesAValidState() throws {
        var look = try makeLook()
        look.settings["Contrast2012"] = 500
        look.settings["Highlights2012"] = -400
        look.settings["PostCropVignetteAmount"] = nil
        look.settings["NoSuchSetting"] = 3
        let result = look.applied(to: try develop(["PostCropVignetteAmount": -60]), defaults: PhotoDefaults())
        XCTAssertEqual(result.value("Contrast2012"), 100)
        XCTAssertEqual(result.value("Highlights2012"), -100)
        XCTAssertEqual(result.value("PostCropVignetteAmount"), -60, "a setting the look does not have stays as it was, as with a Lightroom preset")
        // What comes out passes the editor's own validation.
        XCTAssertEqual(try EditingState(json: result.json), result)
    }

    func testALookSavedBeforeCameraRawNamesStillReplacesTheWholeLook() throws {
        let old: JSONValue = [
            "global": ["contrast": 20, "exposureEV": 1, "temperature": 5000], "temperatureShift": 300, "tintShift": 0,
            "curves": ["rgb": [[0, 0.1], [1, 1]]], "hsl": ["blue": ["saturation": -10]], "grading": ["shadows": ["hue": 200, "saturation": 0.1]],
        ]
        let look = try JSONDecoder().decode(Look.self, from: try JSONEncoder().encode(old))
        XCTAssertEqual(look.settings["Contrast2012"], 20)
        XCTAssertNil(look.settings["Exposure2012"])
        XCTAssertEqual(look.settings["SaturationAdjustmentBlue"], -10)
        XCTAssertEqual(look.settings["SplitToningShadowSaturation"], 10)
        XCTAssertEqual(look.settings["ToneCurvePV2012"], [[0, 25.5], [255, 255]])
        XCTAssertEqual(look.settings["Clarity2012"], 0, "what it did not carry is at its default")
        XCTAssertEqual(look.temperatureShift, 300)
    }

    func testALookRoundTripsThroughCodable() throws {
        let look = try makeLook()
        let data = try JSONEncoder().encode(look)
        XCTAssertEqual(try JSONDecoder().decode(Look.self, from: data), look)

        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(Set(json.objectValue?.keys.map { $0 } ?? []), ["settings", "temperatureShift", "tintShift"])
        XCTAssertEqual(json["temperatureShift"], 500)
        XCTAssertNil(json["crop"])
        XCTAssertNil(json["detail"])
    }

    // MARK: Collection

    func testSaveAddsAFilterAndReturnsIt() throws {
        var collection = StyleCollection()
        XCTAssertEqual(collection.styles, [])
        let saved = collection.save(name: "Warm film", look: try makeLook(), id: "f1", now: referenceDate)
        XCTAssertEqual(saved, Style(id: "f1", name: "Warm film", createdAt: referenceDate, look: try makeLook()))
        XCTAssertEqual(collection.styles, [try XCTUnwrap(saved)])

        collection.save(name: "Cool night", look: try makeLook(), id: "f2", now: referenceDate.addingTimeInterval(60))
        XCTAssertEqual(collection.styles.map(\.name), ["Warm film", "Cool night"])
        XCTAssertEqual(collection.styles.map(\.id), ["f1", "f2"])
    }

    func testSaveUnderAnExistingNameReplacesTheLookWhateverTheCase() throws {
        var collection = StyleCollection()
        let first = try makeLook()
        var second = first
        second.settings["Contrast2012"] = 40
        collection.save(name: "Warm film", look: first, id: "f1", now: referenceDate)
        let replaced = collection.save(name: "WARM FILM", look: second, id: "f2", now: referenceDate.addingTimeInterval(3600))

        XCTAssertEqual(collection.styles.count, 1)
        XCTAssertEqual(replaced?.id, "f1", "the filter keeps its identity")
        XCTAssertEqual(replaced?.createdAt, referenceDate, "and the day it was made")
        XCTAssertEqual(replaced?.name, "WARM FILM", "the name takes the new spelling")
        XCTAssertEqual(replaced?.look, second)
        XCTAssertEqual(collection.styles.first, replaced)
    }

    func testSaveCleansTheName() throws {
        var collection = StyleCollection()
        XCTAssertEqual(collection.save(name: "  Warm film \n", look: try makeLook(), id: "f1", now: referenceDate)?.name, "Warm film")
        let long = String(repeating: "a", count: 75)
        XCTAssertEqual(collection.save(name: long, look: try makeLook(), id: "f2", now: referenceDate)?.name, String(repeating: "a", count: 60))
        // The padded spelling of an existing name is the same filter.
        collection.save(name: "\twarm FILM  ", look: try makeLook(), id: "f3", now: referenceDate)
        XCTAssertEqual(collection.styles.map(\.id), ["f1", "f2"])
        XCTAssertEqual(collection.styles.first?.name, "warm FILM")
    }

    func testSaveRefusesAnEmptyName() throws {
        var collection = StyleCollection()
        XCTAssertNil(collection.save(name: "", look: try makeLook(), id: "f1", now: referenceDate))
        XCTAssertNil(collection.save(name: "  \n\t ", look: try makeLook(), id: "f2", now: referenceDate))
        XCTAssertEqual(collection.styles, [])
    }

    func testCleanNameTrimsAndLimitsLength() {
        XCTAssertEqual(StyleCollection.cleanName("  Portra  "), "Portra")
        XCTAssertEqual(StyleCollection.cleanName("Two  words"), "Two  words")
        XCTAssertEqual(StyleCollection.cleanName(" \n "), "")
        XCTAssertEqual(StyleCollection.cleanName(String(repeating: "é", count: 61)).count, 60)
        XCTAssertEqual(StyleCollection.cleanName(String(repeating: "x", count: 60)).count, 60)
    }

    func testNamedFindsAFilterWithoutRegardToCaseOrPadding() throws {
        var collection = StyleCollection()
        collection.save(name: "Warm film", look: try makeLook(), id: "f1", now: referenceDate)
        XCTAssertEqual(collection.named("Warm film")?.id, "f1")
        XCTAssertEqual(collection.named("warm FILM")?.id, "f1")
        XCTAssertEqual(collection.named("  Warm film ")?.id, "f1")
        XCTAssertNil(collection.named("Warm"))
        XCTAssertNil(collection.named(""))
    }

    func testRenameChangesTheNameUnlessItBelongsToAnotherFilter() throws {
        var collection = StyleCollection()
        collection.save(name: "Warm film", look: try makeLook(), id: "f1", now: referenceDate)
        collection.save(name: "Cool night", look: try makeLook(), id: "f2", now: referenceDate)

        XCTAssertTrue(collection.rename(id: "f1", to: "  Golden hour "))
        XCTAssertEqual(collection.styles.map(\.name), ["Golden hour", "Cool night"])
        XCTAssertNil(collection.named("Warm film"))

        XCTAssertFalse(collection.rename(id: "f1", to: "cool NIGHT"), "the name belongs to another filter")
        XCTAssertFalse(collection.rename(id: "f1", to: "   "), "an empty name is refused")
        XCTAssertFalse(collection.rename(id: "missing", to: "Anything"), "there is no such filter")
        XCTAssertEqual(collection.styles.map(\.name), ["Golden hour", "Cool night"])

        XCTAssertTrue(collection.rename(id: "f1", to: "GOLDEN HOUR"), "a filter may change the spelling of its own name")
        XCTAssertEqual(collection.styles.first?.name, "GOLDEN HOUR")
        XCTAssertEqual(collection.styles.first?.id, "f1")
    }

    func testDeleteRemovesOnlyThatFilter() throws {
        var collection = StyleCollection()
        collection.save(name: "Warm film", look: try makeLook(), id: "f1", now: referenceDate)
        collection.save(name: "Cool night", look: try makeLook(), id: "f2", now: referenceDate)
        collection.delete(id: "f1")
        XCTAssertEqual(collection.styles.map(\.id), ["f2"])
        collection.delete(id: "missing")
        XCTAssertEqual(collection.styles.map(\.id), ["f2"])
        // The name is free again.
        XCTAssertEqual(collection.save(name: "Warm film", look: try makeLook(), id: "f3", now: referenceDate)?.id, "f3")
        collection.delete(id: "f2")
        collection.delete(id: "f3")
        XCTAssertEqual(collection, StyleCollection())
    }

    func testACollectionRoundTripsThroughCodable() throws {
        var collection = StyleCollection()
        collection.save(name: "Warm film", look: try makeLook(), id: "f1", now: referenceDate)
        collection.save(name: "Plain", look: Look(state: EditingState(), defaults: PhotoDefaults()), id: "f2", now: referenceDate.addingTimeInterval(day))
        let data = try JSONEncoder().encode(collection)
        let restored = try JSONDecoder().decode(StyleCollection.self, from: data)
        XCTAssertEqual(restored, collection)
        XCTAssertEqual(restored.styles.map(\.createdAt), [referenceDate, referenceDate.addingTimeInterval(day)])
        XCTAssertEqual(try JSONDecoder().decode(StyleCollection.self, from: try JSONEncoder().encode(StyleCollection())), StyleCollection())
    }

    func testAFilterAppliedToAnotherPhotoKeepsThatPhotosFrame() throws {
        var collection = StyleCollection()
        collection.save(name: "Warm film", look: try makeLook(), id: "f1", now: referenceDate)
        let style = try XCTUnwrap(collection.named("warm film"))
        let target = try edited(EditingState(defaults: targetDefaults)) { try $0.setCrop(["rotation": 180]) }
        let result = style.applied(to: target, defaults: targetDefaults)
        XCTAssertEqual(result.crop.rotation, 180)
        XCTAssertEqual(result.value("Contrast2012"), 15)
        XCTAssertEqual(result.changes(from: target).map(\.path).filter { $0.hasPrefix("crop") || $0.hasPrefix("detail") }, [])
    }

    func testAStyleSaysWhatItIsMadeOf() throws {
        var state = EditingState()
        try state.set(["Contrast2012": 25, "Temperature": 7000])
        try state.set(["GrainAmount": 20])
        let edit = Style(id: "a", name: "Warm film", createdAt: Date(), look: Look(state: state, defaults: PhotoDefaults()))
        XCTAssertEqual(edit.json["look"]?["settings"]?["Contrast2012"], 25)
        XCTAssertEqual(edit.json["look"]?["temperatureShift"], 500)
        XCTAssertNil(edit.json["look"]?["settings"]?["Temperature"], "white balance is a shift, not a value")
        XCTAssertEqual(edit.json["look"]?["settings"]?["GrainAmount"], 20)
    }
}
