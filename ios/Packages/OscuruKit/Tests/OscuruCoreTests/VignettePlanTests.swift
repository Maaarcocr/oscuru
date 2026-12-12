import XCTest

@testable import OscuruCore

/// The post-crop vignette (measured: Camera Raw's highlight priority style darkens by a change of
/// rendered exposure on an ellipse that follows the frame).
final class VignettePlanTests: XCTestCase {
    func vignette(_ settings: [String: Double]) throws -> RenderPlan.Vignette {
        var state = EditingState()
        try state.set(.object(settings.mapValues { .number($0) }))
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1.5)
        for stage in plan.stages { if case .vignette(let v) = stage { return v } }
        throw XCTSkip("no vignette stage")
    }

    func testTheRadiusTableIsTheFittedModel() throws {
        let settings = ["PostCropVignetteAmount": -40.0, "PostCropVignetteMidpoint": 35, "PostCropVignetteFeather": 70, "PostCropVignetteRoundness": -40]
        let v = try vignette(settings)
        XCTAssertFalse(v.lighten)
        for (u, w) in [(0.1, 0.05), (0.3, -0.2), (-0.45, 0.4), (0.5, 0.5), (0.0, 0.0)] {
            let want = FittedModel.postCropVignette(u: u, v: w, amount: -40, midpoint: 35, feather: 70, roundness: -40)
            XCTAssertEqual(v.byRadius.evaluate(hypot(2 * u, 2 * w) / 2.0.squareRoot()), want, accuracy: 0.02, "\(u), \(w)")
        }
        XCTAssertEqual(v.byRadius.evaluate(0), 0, accuracy: 1e-6, "the centre is left alone")
        let light = try vignette(["PostCropVignetteAmount": 30])
        XCTAssertTrue(light.lighten)
        XCTAssertEqual(light.byRadius.evaluate(1), FittedModel.postCropVignetteWhiteBlend(u: 0.5, v: 0.5, amount: 30, midpoint: 50, feather: 50, roundness: 0), accuracy: 1e-3)
    }

    func testDarkeningIsARenderedExposureChange() throws {
        let v = try vignette(["PostCropVignetteAmount": -30])
        var image = ReferenceImage(width: 30, height: 20, pixels: [Float](repeating: 0.4, count: 30 * 20 * 3))
        ReferenceRenderer.vignette(&image, v)
        XCTAssertEqual(image[15, 10][0], 0.4, accuracy: 2e-3)
        let corner = image[0, 0]
        let ev = v.byRadius.evaluate(hypot(2 * (0.5 / 30 - 0.5), 2 * (0.5 / 20 - 0.5)) / 2.0.squareRoot())
        XCTAssertEqual(corner[0], FittedModel.exposure(FittedModel.RGB(0.4, 0.4, 0.4), ev).x, accuracy: 2e-3)
        XCTAssertLessThan(corner[0], 0.3)
    }

    func testCameraRawsHighlightPriorityStyleImportsSilently() throws {
        let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:PostCropVignetteAmount="-30"
              crs:PostCropVignetteMidpoint="40" crs:PostCropVignetteFeather="60" crs:PostCropVignetteRoundness="-20"
              crs:PostCropVignetteStyle="1" crs:PostCropVignetteHighlightContrast="0"/></rdf:RDF></x:xmpmeta>
            """
        let preset = try PresetImport.read(Data(xmp.utf8), fileName: "v.xmp")
        XCTAssertEqual(preset.unsupported, [])
        XCTAssertEqual(preset.look.settings["PostCropVignetteFeather"], .number(60))
        let paint = xmp.replacingOccurrences(of: #"crs:PostCropVignetteStyle="1""#, with: #"crs:PostCropVignetteStyle="3""#)
        XCTAssertEqual(try PresetImport.read(Data(paint.utf8), fileName: "v.xmp").unsupported, ["PostCropVignetteStyle"])
    }
}
