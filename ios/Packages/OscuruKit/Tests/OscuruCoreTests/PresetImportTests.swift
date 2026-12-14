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
            crs:Sharpness="75"
            crs:SharpenRadius="+1.5"
            crs:SharpenDetail="42"
            crs:SharpenEdgeMasking="68"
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
             <rdf:li>
              <rdf:Description crs:What="Correction" crs:CorrectionAmount="1" crs:CorrectionActive="true" crs:CorrectionName="Dark sky"
                crs:LocalExposure2012="-0.125" crs:LocalSaturation="0.2" crs:LocalToningHue="210" crs:LocalToningSaturation="0.1" crs:LocalMoire="0.3">
               <crs:CorrectionMasks>
                <rdf:Seq>
                 <rdf:li crs:What="Mask/Image" crs:MaskActive="true" crs:MaskBlendMode="0" crs:MaskInverted="false" crs:MaskValue="1" crs:MaskSubType="2"/>
                 <rdf:li crs:What="Mask/Gradient" crs:MaskBlendMode="1" crs:MaskInverted="false" crs:ZeroX="0.5" crs:ZeroY="0.4" crs:FullX="0.5" crs:FullY="0.7"/>
                 <rdf:li>
                  <rdf:Description crs:What="Mask/RangeMask" crs:MaskBlendMode="1" crs:MaskInverted="true" crs:MaskSubType="0">
                   <crs:CorrectionRangeMask crs:Version="3" crs:Type="2" crs:Invert="false" crs:LumRange="0.4 0.5 1 1" crs:LumFeather="50"/>
                  </rdf:Description>
                 </rdf:li>
                </rdf:Seq>
               </crs:CorrectionMasks>
               <crs:MainCurve><rdf:Seq><rdf:li>0, 10</rdf:li><rdf:li>255, 255</rdf:li></rdf:Seq></crs:MainCurve>
              </rdf:Description>
             </rdf:li>
             <rdf:li>
              <rdf:Description crs:What="Correction" crs:CorrectionAmount="0.5" crs:CorrectionName="Background" crs:LocalClarity2012="-0.4">
               <crs:CorrectionMasks>
                <rdf:Seq>
                 <rdf:li crs:What="Mask/Image" crs:MaskBlendMode="0" crs:MaskInverted="true" crs:MaskSubType="1"/>
                 <rdf:li crs:What="Mask/CircularGradient" crs:MaskBlendMode="1" crs:MaskInverted="true" crs:Top="0.1" crs:Left="0.2" crs:Bottom="0.9" crs:Right="0.8" crs:Angle="10" crs:Feather="60" crs:Flipped="true"/>
                </rdf:Seq>
               </crs:CorrectionMasks>
              </rdf:Description>
             </rdf:li>
             <rdf:li>
              <rdf:Description crs:What="Correction" crs:CorrectionName="Lips" crs:LocalSaturation="0.3">
               <crs:CorrectionMasks><rdf:Seq><rdf:li crs:What="Mask/Image" crs:MaskSubType="3" crs:MaskSubCategoryID="6"/></rdf:Seq></crs:CorrectionMasks>
              </rdf:Description>
             </rdf:li>
            </rdf:Seq>
           </crs:MaskGroupBasedCorrections>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """

    private func dng(_ packet: String?) -> Data {
        var writer = DNGWriter(width: 2, height: 2)
        if let packet { writer.tags[TIFFTag.xmp] = Array(packet.utf8) + [0] }
        return writer.data(samples: [0, 100, 100, 200])
    }

    func testDNGUsesTheNamedPresetRatherThanThePhotosLaterEdits() throws {
        let packet = """
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/">
              <rdf:Description crs:Contrast2012="-15" crs:Texture="20" crs:HasSettings="True">
                <crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 0</rdf:li><rdf:li>255, 255</rdf:li></rdf:Seq></crs:ToneCurvePV2012>
                <crs:Preset><rdf:Description crs:Name="Winter Light" crs:Amount="1">
                  <crs:Parameters><rdf:Description crs:AsShotTemperature="5300" crs:WhiteBalance="Custom" crs:Temperature="4500"
                    crs:Tint="+3" crs:Contrast2012="+24" crs:Exposure2012="+0.75">
                    <crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 12</rdf:li><rdf:li>255, 230</rdf:li></rdf:Seq></crs:ToneCurvePV2012>
                  </rdf:Description></crs:Parameters>
                </rdf:Description></crs:Preset>
              </rdf:Description>
            </rdf:RDF>
            """
        let data = dng(packet)
        let preset = try PresetImport.read(data, fileName: "IMG_0123.DNG")
        XCTAssertEqual(preset.name, "Winter Light")
        XCTAssertTrue(preset.unsupported.isEmpty)
        XCTAssertNil(preset.look.settings["Texture"])
        let style = Style(id: "winter", name: preset.name, createdAt: Date(), look: preset.look)
        let saved = try JSONDecoder().decode(Style.self, from: JSONEncoder().encode(style))
        let state = saved.applied(to: EditingState(), defaults: PhotoDefaults())
        XCTAssertEqual(state.value("Temperature"), 4500)
        XCTAssertEqual(state.value("Tint"), 3)
        XCTAssertEqual(state.value("Exposure2012"), 0.75)
        XCTAssertEqual(state.value("Contrast2012"), 24)
        XCTAssertEqual(state.develop.curve("ToneCurvePV2012"), [[0, 12], [255, 230]])
        XCTAssertEqual(try DNG.frame(of: data).samples, [0, 100, 100, 200])
    }

    func testDNGWithOnlyDevelopEditsMatchesTheEquivalentSidecarIncludingMasksAndProfile() throws {
        let packet = xmp.replacingOccurrences(of: "Soft Teal", with: "")
        let fromPhoto = try PresetImport.read(dng(packet), fileName: "Lake.dng")
        XCTAssertEqual(fromPhoto.name, "Lake")
        XCTAssertEqual(fromPhoto, try PresetImport.read(Data(packet.utf8), fileName: "Lake.xmp"))
    }

    func testDNGWithNoUsableEditsOrWithDamagedMetadataCannotCreateABlankStyle() throws {
        let header = #"<rdf:Description xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" "#
        let plain = dng(header + #"crs:Version="17"/>"#)
        let disabled = dng(header + #"crs:HasSettings="False" crs:Contrast2012="0"/>"#)
        var noPacket = dng(nil)
        noPacket.append(Data(xmp.utf8))  // An unreferenced packet must never be picked up.
        for data in [plain, disabled, noPacket, dng("<broken>"), dng(xmp).prefix(800), Data(xmp.utf8)] {
            XCTAssertThrowsError(try PresetImport.read(data, fileName: "Test.dng"))
        }
    }

    func testPresetWithLensProfileOffKeepsTheCurrentLensGeometry() throws {
        let packet = xmp.replacingOccurrences(of: #"LensProfileEnable="1""#, with: #"LensProfileEnable="0""#)
        let defaults = PhotoDefaults()
        var uncorrected = EditingState(defaults: defaults)
        try uncorrected.set(["LensProfileEnable": 0])
        let template = "s = { value = { settings = { LensProfileEnable = 0, Contrast2012 = -20, }, }, }"
        let files = [("Lake.xmp", Data(packet.utf8)), ("Lake.dng", dng(packet)), ("Lake.lrtemplate", Data(template.utf8))]
        for (file, data) in files {
            let preset = try PresetImport.read(data, fileName: file)
            XCTAssertNil(preset.look.settings["LensProfileEnable"])
            XCTAssertFalse(preset.unsupported.contains("LensProfileEnable"))
            XCTAssertEqual(preset.look.settings["Contrast2012"], -20)
            for photo in [EditingState(defaults: defaults), uncorrected] {
                let result = preset.look.applied(to: photo, defaults: defaults)
                XCTAssertEqual(result.develop["LensProfileEnable"], photo.develop["LensProfileEnable"])
            }
        }
    }

    func testReadsAnXMPPreset() throws {
        let preset = try PresetImport.read(Data(xmp.utf8), fileName: "soft-teal.xmp")
        XCTAssertEqual(preset.name, "Soft Teal")
        XCTAssertEqual(preset.profile, "Adobe Monochrome")
        XCTAssertEqual(preset.localAdjustments, 2)
        XCTAssertEqual(preset.unsupported, ["mask \"Dark sky\": LocalMoire", "mask \"Lips\": image 3"])
        let developed = preset.look.applied(to: EditingState(), defaults: PhotoDefaults()).develop
        XCTAssertEqual(developed["Sharpness"], 75)
        XCTAssertEqual(developed["SharpenRadius"], 1.5)
        XCTAssertEqual(developed["SharpenDetail"], 42)
        XCTAssertEqual(developed["SharpenEdgeMasking"], 68)
        let sky = try XCTUnwrap(preset.look.local.first { $0.name == "Dark sky" })
        XCTAssertEqual(sky.mask.area.type, "sky")
        XCTAssertEqual(sky.mask.subtract.first?.from, [0.5, 0.7])
        XCTAssertEqual(sky.mask.subtract.first?.to, [0.5, 0.4])
        let band = try XCTUnwrap(sky.mask.luminance)
        XCTAssertEqual(band.from, 0.40, accuracy: 1e-9, "0.4 to 0.5, ranked 0.05 lower")
        XCTAssertEqual(band.to, 1, accuracy: 1e-9)
        XCTAssertEqual(band.feather, 0.05, accuracy: 1e-9)
        XCTAssertEqual(sky.develop["LocalExposure2012"], FittedModel.localExposureEV(-0.125), "−0.125 is half a stop (measured)")
        XCTAssertEqual(sky.develop["LocalSaturation"], 20)
        XCTAssertEqual(sky.develop["LocalToningHue"], 210)
        XCTAssertEqual(sky.develop["LocalToningSaturation"], 10)
        XCTAssertEqual(sky.develop.curve("ToneCurvePV2012"), [[0, 10], [255, 255]])
        let background = try XCTUnwrap(preset.look.local.first { $0.name == "Background" })
        XCTAssertEqual(background.mask.area.type, "subject")
        XCTAssertTrue(background.mask.area.invert)
        // An inverted subtraction is an intersection; in a Version 2 group Flipped changes nothing.
        let ellipse = try XCTUnwrap(background.mask.intersect.first)
        XCTAssertEqual(ellipse.type, "radial")
        XCTAssertFalse(ellipse.invert)
        // Camera Raw's box as it stands, on the sensor: the renderer turns it as Camera Raw does.
        XCTAssertEqual(ellipse.space, "sensor")
        XCTAssertEqual(ellipse.width, 0.6, accuracy: 1e-9)
        XCTAssertEqual(ellipse.height, 0.8, accuracy: 1e-9)
        XCTAssertEqual(ellipse.angle, 10, accuracy: 1e-9)
        XCTAssertEqual(sky.mask.subtract.first?.space, "sensor")
        XCTAssertTrue(band.rank, "a luminance range is of ranks")
        XCTAssertEqual(ellipse.feather, 0.6, accuracy: 1e-9)
        // The correction's amount scales what it changes.
        XCTAssertEqual(background.develop["LocalClarity2012"], -20)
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
            \t\t\t\t{
            \t\t\t\t\tWhat = "Correction",
            \t\t\t\t\tCorrectionAmount = 1,
            \t\t\t\t\tCorrectionActive = true,
            \t\t\t\t\tLocalExposure2012 = -0.25,
            \t\t\t\t\tCorrectionMasks = {
            \t\t\t\t\t\t{ What = "Mask/Gradient", MaskValue = 1, ZeroX = 0.5, ZeroY = 0.5, FullX = 0.5, FullY = 0, },
            \t\t\t\t\t},
            \t\t\t\t},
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
        XCTAssertEqual(preset.look.local.first?.mask.area.from, [0.5, 0])
        XCTAssertEqual(preset.look.local.first?.develop["LocalExposure2012"], FittedModel.localExposureEV(-0.25))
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

    func testABlackAndWhiteLookNamedWithoutItsParametersTurnsThePhotoGrey() throws {
        let start = xmp.range(of: "<crs:Look>")!.lowerBound
        let end = xmp.range(of: "</crs:Look>")!.upperBound
        let named = xmp.replacingCharacters(
            in: start..<end, with: #"<crs:Look><rdf:Description crs:Name="B&amp;W 11" crs:Amount="1.2"/></crs:Look>"#)
        let preset = try PresetImport.read(Data(named.utf8), fileName: "bw.xmp")
        XCTAssertEqual(preset.profile, "B&W 11")
        XCTAssertEqual(preset.look.settings["ConvertToGrayscale"], .bool(true))
        XCTAssertEqual(preset.look.profile, CreativeProfile(name: "B&W 11", amount: 1.2, tables: nil))
        XCTAssertTrue(PresetImport.isMonochromeLook("Adobe Monochrome"))
        XCTAssertFalse(PresetImport.isMonochromeLook("Vintage 07"))
    }

    /// Measured: a look's own sliders (B&W 11's Contrast, Highlights, Shadows, Clarity) render as the
    /// photo's, times the look's amount.
    func testALooksOwnSettingsAddToThePhotosAtItsAmount() throws {
        let start = xmp.range(of: "<crs:Look>")!.lowerBound
        let end = xmp.range(of: "</crs:Look>")!.upperBound
        let look = #"<crs:Look><rdf:Description crs:Name="B&amp;W 11" crs:Amount="1.5"><crs:Parameters>"#
            + #"<rdf:Description crs:Version="16.0" crs:ConvertToGrayscale="True" crs:Contrast2012="+8" crs:Highlights2012="-50" crs:Clarity2012="+18" crs:Unknown="3"/>"#
            + #"</crs:Parameters></rdf:Description></crs:Look>"#
        let preset = try PresetImport.read(Data(xmp.replacingCharacters(in: start..<end, with: look).utf8), fileName: "bw.xmp")
        let profile = try XCTUnwrap(preset.look.profile)
        XCTAssertEqual(profile.settings, ["Contrast2012": 8, "Highlights2012": -50, "Clarity2012": 18])
        XCTAssertEqual(try CreativeProfile.parse("profile", profile.json), profile, "kept through the state")
        var state = EditingState()
        try state.set(["Contrast2012": -20, "Highlights2012": -80])
        state.profile = profile
        let added = state.develop.adding(profile.settings, times: profile.amount)
        XCTAssertEqual(added["Contrast2012"], -8)
        XCTAssertEqual(added["Highlights2012"], -100, "kept in range")
        XCTAssertEqual(added["Clarity2012"], 27)
        var plain = EditingState()
        try plain.set(["Contrast2012": -8, "Highlights2012": -100, "Clarity2012": 27])
        plain.profile = CreativeProfile(name: "B&W 11", amount: 1.5, tables: nil, settings: ["Contrast2012": 0])
        try state.set(["ConvertToGrayscale": true])
        try plain.set(["ConvertToGrayscale": true])
        XCTAssertEqual(
            RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, camera: "Apple"),
            RenderPlan(state: plain, defaults: PhotoDefaults(), aspect: 1, camera: "Apple"))
        // Lightroom's own presets store the look stubbed: the fitted model's settings stand in.
        let mono = FittedModelParameters.fitted.monochrome
        XCTAssertEqual(CreativeProfile(name: "B&W 11", tables: nil).effectiveSettings, mono.looks["B&W 11"]?.settings)
        XCTAssertEqual(CreativeProfile(name: "Adobe Monochrome", tables: nil).effectiveSettings, mono.settings)
        XCTAssertEqual(CreativeProfile(name: "B&W Red Filter v2", tables: nil).effectiveSettings, mono.settings)
        XCTAssertEqual(CreativeProfile(name: "Vintage 07", tables: "t").effectiveSettings, [:])
        XCTAssertEqual(profile.effectiveSettings, profile.settings, "its own win")
    }

    func testALooksTablesAtTheTopLevelAreTablesNotSettings() throws {
        let text = xmp.replacingOccurrences(of: #"crs:HasSettings="True">"#, with: #"crs:HasSettings="True" crs:Table_0123ABCD="not a table">"#)
        XCTAssertFalse(try PresetImport.read(Data(text.utf8), fileName: "t.xmp").unsupported.contains("Table_0123ABCD"))
    }

    func testARangeOverAGradientOutsideTheFrameCoversTheWholePhoto() throws {
        func gradient(_ zero: (Double, Double), _ full: (Double, Double)) -> JSONValue {
            .object(["What": .string("Mask/Gradient"), "ZeroX": .number(zero.0), "ZeroY": .number(zero.1), "FullX": .number(full.0), "FullY": .number(full.1)])
        }
        let range: JSONValue = .object([
            "What": .string("Mask/RangeMask"), "MaskBlendMode": .number(1), "MaskInverted": .bool(true),
            "CorrectionRangeMask": .object(["Type": .number(2), "LumRange": .string("0.4 0.5 1 1")]),
        ])
        let (mask, notes) = PresetImport.mask([gradient((-3, -3), (-2, -2)), range])
        XCTAssertEqual(notes, [])
        let whole = try XCTUnwrap(mask)
        XCTAssertEqual(whole.area.type, "frame")
        XCTAssertFalse(whole.area.invert)
        XCTAssertNotNil(whole.luminance)
        // Past its zero end everywhere, it covers nothing.
        let none = try XCTUnwrap(PresetImport.area(gradient((-2, -2), (-3, -3))))
        XCTAssertEqual(none.type, "frame")
        XCTAssertTrue(none.invert)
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
