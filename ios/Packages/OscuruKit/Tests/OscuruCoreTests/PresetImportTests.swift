import XCTest

@testable import OscuruCore

final class PresetImportTests: XCTestCase {
    let xmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Adobe XMP Core 7.0-c000 1.000000, 0000/00/00-00:00:00        ">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            crs:PresetType="Normal"
            crs:UUID="6E3F0E2A"
            crs:SupportsAmount="False"
            crs:Version="16.0"
            crs:ProcessVersion="15.4"
            crs:WhiteBalance="Custom"
            crs:Temperature="5200"
            crs:Tint="+8"
            crs:Exposure2012="+0.35"
            crs:Contrast2012="-20"
            crs:Highlights2012="-180"
            crs:Clarity2012="+12"
            crs:HueAdjustmentOrange="-6"
            crs:SplitToningShadowHue="210"
            crs:SplitToningShadowSaturation="18"
            crs:ColorGradeBlending="70"
            crs:LensProfileEnable="1"
            crs:SharpenRadius="+1.0"
            crs:HasSettings="True">
           <crs:Name>
            <rdf:Alt>
             <rdf:li xml:lang="x-default">Soft Teal</rdf:li>
            </rdf:Alt>
           </crs:Name>
           <crs:Look>
            <rdf:Description crs:Name="Adobe Monochrome" crs:Amount="1">
             <crs:Parameters>
              <rdf:Description crs:Version="16.0" crs:ConvertToGrayscale="True">
               <crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 0</rdf:li><rdf:li>255, 255</rdf:li></rdf:Seq></crs:ToneCurvePV2012>
              </rdf:Description>
             </crs:Parameters>
            </rdf:Description>
           </crs:Look>
           <crs:ToneCurvePV2012>
            <rdf:Seq>
             <rdf:li>0, 18</rdf:li>
             <rdf:li>128, 135</rdf:li>
             <rdf:li>128, 136</rdf:li>
             <rdf:li>255, 250</rdf:li>
            </rdf:Seq>
           </crs:ToneCurvePV2012>
           <crs:ToneCurvePV2012Red>
            <rdf:Seq>
             <rdf:li>0, 0</rdf:li>
             <rdf:li>255, 255</rdf:li>
            </rdf:Seq>
           </crs:ToneCurvePV2012Red>
           <crs:Saturation>-10</crs:Saturation>
           <crs:MaskGroupBasedCorrections>
            <rdf:Seq>
             <rdf:li><rdf:Description crs:What="Correction"><crs:CorrectionMasks><rdf:Seq><rdf:li><rdf:Description crs:What="Mask/Image"/></rdf:li></rdf:Seq></crs:CorrectionMasks></rdf:Description></rdf:li>
             <rdf:li><rdf:Description crs:What="Correction"/></rdf:li>
            </rdf:Seq>
           </crs:MaskGroupBasedCorrections>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """

    func testReadsAnXMPPreset() throws {
        let preset = try PresetImport.read(Data(xmp.utf8), fileName: "soft-teal.xmp")
        XCTAssertEqual(preset.name, "Soft Teal")
        XCTAssertEqual(preset.profile, "Adobe Monochrome")
        XCTAssertEqual(preset.localAdjustments, 2)
        XCTAssertEqual(preset.unsupported, ["SharpenRadius"])
        XCTAssertEqual(preset.look.settings["LensProfileEnable"], 1)
        let settings = preset.look.settings
        XCTAssertEqual(settings["Temperature"], 5200)
        XCTAssertEqual(settings["Tint"], 8)
        XCTAssertEqual(settings["Exposure2012"], 0.35)
        XCTAssertEqual(settings["Contrast2012"], -20)
        XCTAssertEqual(settings["Highlights2012"], -100, "clamped")
        XCTAssertEqual(settings["Saturation"], -10, "an element as well as an attribute")
        XCTAssertEqual(settings["HueAdjustmentOrange"], -6)
        XCTAssertEqual(settings["SplitToningShadowHue"], 210)
        XCTAssertEqual(settings["ColorGradeBlending"], 70)
        XCTAssertEqual(settings["ConvertToGrayscale"], .bool(true), "from the monochrome profile")
        XCTAssertEqual(settings["ToneCurvePV2012"], [[0, 18], [128, 135], [255, 250]])
        XCTAssertNil(settings["ToneCurvePV2012Red"], "an identity curve changes nothing")
        XCTAssertNil(settings["PresetType"])
    }

    func testAnImportedLookAppliesToAPhoto() throws {
        let preset = try PresetImport.read(Data(xmp.utf8), fileName: "soft-teal.xmp")
        let defaults = PhotoDefaults(temperature: 6000, tint: 0)
        let state = preset.look.applied(to: EditingState(defaults: defaults), defaults: defaults)
        XCTAssertEqual(state.value("Temperature"), 5200, "the preset's own white balance")
        XCTAssertEqual(state.value("Exposure2012"), 0.35)
        XCTAssertEqual(state.value("Highlights2012"), -100)
        XCTAssertTrue(state.develop.convertToGrayscale)
        XCTAssertEqual(state.develop.curve("ToneCurvePV2012"), [[0, 18], [128, 135], [255, 250]])
    }

    func testAsShotWhiteBalanceIsLeftToThePhoto() throws {
        let text = xmp.replacingOccurrences(of: "crs:WhiteBalance=\"Custom\"", with: "crs:WhiteBalance=\"As Shot\"")
        let preset = try PresetImport.read(Data(text.utf8), fileName: "a.xmp")
        XCTAssertNil(preset.look.settings["Temperature"])
        XCTAssertNil(preset.look.settings["Tint"])
    }

    func testReadsAnLrtemplate() throws {
        let text = """
            s = {
            \tid = "A1B2",
            \tinternalName = "Warm Film",
            \ttitle = ZSTR "$$$/Presets/WarmFilm=Warm Film",
            \ttype = "Develop",
            \tvalue = {
            \t\tsettings = {
            \t\t\tContrast2012 = 15,
            \t\t\tVibrance = -8,
            \t\t\tConvertToGrayscale = false,
            \t\t\tToneCurvePV2012 = {
            \t\t\t\t0,
            \t\t\t\t20,
            \t\t\t\t255,
            \t\t\t\t240,
            \t\t\t},
            \t\t\tGrainAmount = 25,
            \t\t\tVignetteAmount = -10, -- lens vignetting
            \t\t\tGradientBasedCorrections = {
            \t\t\t\t{ What = "Correction", Exposure = 0.5, },
            \t\t\t},
            \t\t\t["Dehaze"] = 5,
            \t\t},
            \t\tuuid = "C3D4",
            \t},
            \tversion = 0,
            }
            """
        let preset = try PresetImport.read(Data(text.utf8), fileName: "Warm Film.lrtemplate")
        XCTAssertEqual(preset.name, "Warm Film")
        XCTAssertNil(preset.profile)
        XCTAssertEqual(preset.localAdjustments, 1)
        XCTAssertEqual(preset.unsupported, [])
        XCTAssertEqual(preset.look.settings["VignetteAmount"], -10)
        XCTAssertEqual(preset.look.settings["Contrast2012"], 15)
        XCTAssertEqual(preset.look.settings["Vibrance"], -8)
        XCTAssertEqual(preset.look.settings["Dehaze"], 5)
        XCTAssertEqual(preset.look.settings["GrainAmount"], 25)
        XCTAssertEqual(preset.look.settings["ConvertToGrayscale"], .bool(false))
        XCTAssertEqual(preset.look.settings["ToneCurvePV2012"], [[0, 20], [255, 240]])
    }

    func testSomethingElseIsNotAPreset() {
        XCTAssertThrowsError(try PresetImport.read(Data("<html><body/></html>".utf8), fileName: "page.xmp"))
        XCTAssertThrowsError(try PresetImport.read(Data("s = { title = \"x\" }".utf8), fileName: "x.lrtemplate"))
        XCTAssertThrowsError(try PresetImport.read(Data("s = { title = ".utf8), fileName: "y.lrtemplate"))
    }

    func testTheNameFallsBackToTheFile() throws {
        let text = xmp.replacingOccurrences(of: "Soft Teal", with: " ")
        XCTAssertEqual(try PresetImport.read(Data(text.utf8), fileName: "My Look.xmp").name, "My Look")
    }
}

final class PresetIntentTests: XCTestCase {
    func testTheAssistantIsToldWhatDidNotCarryOver() {
        let preset = ImportedPreset(
            name: "Dusk", look: Look(settings: ["Contrast2012": 10]), profile: "Adobe Vivid", unsupported: ["PerspectiveUpright"], localAdjustments: 2)
        let intent = Agent.presetIntent(preset)
        XCTAssertTrue(intent.hasPrefix("[New style] [Lightroom preset]"))
        XCTAssertTrue(intent.contains("\"Dusk\""))
        XCTAssertTrue(intent.contains("PerspectiveUpright"))
        XCTAssertTrue(intent.contains("Adobe Vivid"))
        XCTAssertTrue(intent.contains("\"localAdjustments\":2"))
    }
}
