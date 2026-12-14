import Foundation
import OscuruCore
import Testing

@testable import OscuruGPU

/// The pictures an app asks for: frame sizes, regions, mask previews, depth, tiles, and mattes
/// brought through the geometry.
@Suite(.serialized) struct PictureTests {
    let gpu: GPU
    let renderer: Renderer

    init() throws {
        gpu = try GPU.shared()
        renderer = try Renderer(gpu: gpu)
    }

    /// A state's plan over a developed image of `width` × `height`.
    func plan(_ state: EditingState, width: Int, height: Int, proxyEdge: Int = 1024, space: RenderPlan.Output.Space = .displayP3) -> RenderPlan {
        var plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: Double(width) / Double(height), output: RenderPlan.Output(space: space))
        plan.proxyEdge = proxyEdge
        return plan
    }

    func state(_ configure: (inout EditingState) throws -> Void) rethrows -> EditingState {
        var state = EditingState(defaults: PhotoDefaults())
        try configure(&state)
        return state
    }

    // MARK: Sizes

    @Test func theFrameIsAsBigAsWhatItShowsOfTheDevelopedImage() throws {
        #expect(plan(EditingState(defaults: PhotoDefaults()), width: 400, height: 300).frameSize(sourceWidth: 400, sourceHeight: 300) == (400, 300))
        let turned = state {
            $0.crop.rotation = 90
            $0.crop.width = 0.5
            $0.crop.height = 0.8
        }
        let size = plan(turned, width: 400, height: 300).frameSize(sourceWidth: 400, sourceHeight: 300)
        // Turned, the frame is 300 wide and 400 high; half of one and four fifths of the other.
        #expect(abs(size.width - 150) < 1e-6 && abs(size.height - 320) < 1e-6, "\(size)")
        let straightened = state { $0.crop.angle = 10 }
        let trim = EditingState.straightenScale(angle: 10, aspect: 400.0 / 300)
        let kept = plan(straightened, width: 400, height: 300).frameSize(sourceWidth: 400, sourceHeight: 300)
        #expect(abs(kept.width - 400 * trim) < 1e-6 && abs(kept.height - 300 * trim) < 1e-6, "\(kept) for a trim of \(trim)")
    }

    @Test func manualTransformsPreserveTheCroppedCanvas() throws {
        for key in ["PerspectiveHorizontal", "PerspectiveScale", "LensManualDistortionAmount"] {
            var edit = try state { try $0.set([key: .number(key == "PerspectiveScale" ? 50 : 100)]) }
            func frame(_ state: EditingState) -> RenderPlan {
                RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1.5, focalLength35mm: 105)
            }
            #expect(frame(edit).renderSize(sourceWidth: 6000, sourceHeight: 4000, maxEdge: 0) == (6000, 4000))
            #expect(frame(edit).renderSize(sourceWidth: 6000, sourceHeight: 4000, maxEdge: 1200) == (1200, 800))
            edit.crop.rotation = 90
            edit.crop.width = 0.5
            edit.crop.height = 0.8
            #expect(frame(edit).renderSize(sourceWidth: 6000, sourceHeight: 4000, maxEdge: 0) == (2000, 4800))
            #expect(frame(edit).renderSize(sourceWidth: 6000, sourceHeight: 4000, maxEdge: 1200) == (500, 1200))
        }
    }

    @Test func aCropAndScaleCanCancelWithoutRestoringTheOriginalDimensions() throws {
        let edit = try state {
            try $0.set(["PerspectiveScale": 50])
            $0.crop.x = 0.25
            $0.crop.y = 0.25
            $0.crop.width = 0.5
            $0.crop.height = 0.5
        }
        let frame = plan(edit, width: 4000, height: 3000)
        #expect(frame.renderSize(sourceWidth: 4000, sourceHeight: 3000, maxEdge: 0) == (2000, 1500))
    }

    @Test func previewsAreScaledByWhatTheyShowAndNeverEnlarged() throws {
        let plan = plan(EditingState(defaults: PhotoDefaults()), width: 400, height: 200)
        #expect(plan.renderSize(sourceWidth: 400, sourceHeight: 200, maxEdge: 100) == (100, 50))
        #expect(plan.renderSize(sourceWidth: 400, sourceHeight: 200, maxEdge: 0) == (400, 200))
        #expect(plan.renderSize(sourceWidth: 400, sourceHeight: 200, maxEdge: 5000) == (400, 200))
        // Half the frame across shows 200 × 200 of it: at 100, the frame is half size.
        let half = FrameRegion(x: 0.5, y: 0, width: 0.5, height: 1)
        #expect(plan.renderSize(sourceWidth: 400, sourceHeight: 200, maxEdge: 100, region: half) == (200, 100))
        #expect(half.pixels(width: 200, height: 100) == PixelRect(x: 100, y: 0, width: 100, height: 100))
        // Outside the frame: its nearest pixel.
        #expect(FrameRegion(x: 1.2, y: 0.5, width: 0.1, height: 0.1).pixels(width: 200, height: 100) == PixelRect(x: 199, y: 50, width: 1, height: 1))
    }

    // MARK: Pictures

    @Test func aRegionIsThatPartOfTheWholePicture() throws {
        let source = ImageSource(chart(width: 240, height: 180, seed: 4))
        let edited = try state {
            try $0.set(["Exposure2012": .number(0.4), "Clarity2012": .number(40), "Texture": .number(30), "Sharpness": .number(60)])
            $0.crop.angle = 4
        }
        // A coarse tier of 48, so the frame renders by regions.
        let plan = plan(edited, width: 240, height: 180, proxyEdge: 48)
        let whole = try renderer.picture(plan, source: source, maxEdge: 0)
        let region = FrameRegion(x: 0.3, y: 0.2, width: 0.45, height: 0.5)
        let part = try renderer.picture(plan, source: source, maxEdge: 0, region: region)
        let rect = region.pixels(width: whole.width, height: whole.height)
        #expect(part.width == rect.width && part.height == rect.height)
        #expect(part.pixels == crop(whole, rect), "a region's pixels are the whole picture's")
        // A small frame renders whole and is cut.
        let small = self.plan(edited, width: 240, height: 180)
        let wholeSmall = try renderer.picture(small, source: source, maxEdge: 0)
        #expect(try renderer.picture(small, source: source, maxEdge: 0, region: region).pixels == crop(wholeSmall, region.pixels(width: wholeSmall.width, height: wholeSmall.height)))
    }

    @Test func tilesMakeTheWholePicture() throws {
        let source = ImageSource(chart(width: 200, height: 150, seed: 6))
        let edited = try state { try $0.set(["Dehaze": .number(30), "Shadows2012": .number(50), "GrainAmount": .number(30)]) }
        let plan = plan(edited, width: 200, height: 150, proxyEdge: 40)
        let whole = try renderer.picture(plan, source: source, maxEdge: 0)
        var assembled = Data(count: whole.pixels.count)
        var tiles = 0
        let size = try renderer.renderTiles(plan, source: source, tile: 37) { rect, pixels in
            tiles += 1
            for row in 0..<rect.height {
                let from = row * rect.width * 4
                let to = ((rect.y + row) * whole.width + rect.x) * 4
                assembled.replaceSubrange(to..<(to + rect.width * 4), with: pixels[from..<(from + rect.width * 4)])
            }
        }
        #expect(size == (whole.width, whole.height))
        #expect(tiles == 6 * 5)
        #expect(assembled == whole.pixels)
    }

    @Test func aMaskShownIsPaintedRedAndMeasured() throws {
        let source = ImageSource(ReferenceImage(width: 160, height: 120) { _, _ in [0.18, 0.18, 0.18] })
        // A gradient from all at the left edge to nothing at the right, falling off as Camera Raw's
        // does (FittedModel.linearMask): a little under half the frame.
        var area = MaskArea(type: "linear")
        area.from = [0, 0.5]
        area.to = [1, 0.5]
        let covered = (0..<160).reduce(0.0) { $0 + FittedModel.linearMask(1 - (Double($1) + 0.5) / 160) } / 160
        for proxyEdge in [1024, 40] {
            var plan = plan(EditingState(defaults: PhotoDefaults()), width: 160, height: 120, proxyEdge: proxyEdge)
            plan.masks.append(RenderPlan.MaskPlan(mask: Mask(area: area)))
            let shown = try renderer.picture(plan, source: source, maxEdge: 0, showing: plan.masks.count - 1)
            let coverage = try #require(shown.coverage)
            #expect(abs(coverage - covered) < 0.01, "covers \(coverage), not \(covered), at proxy \(proxyEdge)")
            let left = pixel(shown, 1, 60)
            let right = pixel(shown, 158, 60)
            #expect(left.r > left.g + 100, "red where the mask is: \(left)")
            #expect(abs(right.r - right.g) < 3, "the photo where it is not: \(right)")
            // A region still says how much of the frame the mask covers.
            let zoomed = try renderer.picture(plan, source: source, maxEdge: 0, region: FrameRegion(x: 0.8, y: 0, width: 0.2, height: 1), showing: plan.masks.count - 1)
            #expect(abs(try #require(zoomed.coverage) - covered) < 0.01)
        }
    }

    // MARK: Mattes

    @Test func mattesFollowTheFrame() throws {
        // A subject on the left half of the developed image.
        let matte = Matte(width: 40, height: 30, values: (0..<1200).map { $0 % 40 < 20 ? 1 : 0 })
        let flipped = plan(state { $0.crop.flipHorizontal = true }, width: 400, height: 300)
        let framed = matte.framed(through: flipped.geometryStage, sourceWidth: 400, sourceHeight: 300, width: 40, height: 30)
        #expect(framed.sample(0.1, 0.5) < 0.01 && framed.sample(0.9, 0.5) > 0.99, "flipped, the subject is on the right")
        let left = plan(state { $0.crop.width = 0.5 }, width: 400, height: 300)
        let cropped = matte.framed(through: left.geometryStage, sourceWidth: 400, sourceHeight: 300, width: 20, height: 30)
        #expect(cropped.values.allSatisfy { $0 > 0.99 }, "cropped to the left half, it fills the frame")
        // The frame shows half the developed image across: twice the matte's points per frame.
        #expect(Matte.framedSize(of: matte, frame: left.frameSize(sourceWidth: 400, sourceHeight: 300), sourceWidth: 400, sourceHeight: 300) == (20, 30))
        // What the model found is decided over the whole photo: cropped out of the frame, the
        // subject is still found (so its background is the whole frame).
        let right = plan(state { $0.crop.x = 0.5; $0.crop.width = 0.5 }, width: 400, height: 300)
        let away = matte.framed(through: right.geometryStage, sourceWidth: 400, sourceHeight: 300, width: 20, height: 30)
        #expect(away.values.allSatisfy { $0 < 0.01 } && matte.found && away.found, "cropped away, the subject is still found")
        // A matte none of which reaches `ReferenceRenderer.foundMatte` found nothing, and is not framed.
        let faint = Matte(width: 40, height: 30, values: (0..<1200).map { Float($0 % 40) / 100 })
        #expect(!faint.found && Matte(width: 1, height: 1, values: [0.5]).found)
        var plan = flipped
        plan.masks = [RenderPlan.MaskPlan(mask: Mask(area: MaskArea(type: "subject")))]
        #expect(PhotoMattes(found: { _ in faint }).framed(for: plan, sourceWidth: 400, sourceHeight: 300).matte(MaskArea(type: "subject")) == nil)

        var mattes = PhotoMattes(found: { $0 == "subject" ? matte : nil })
        var asked = 0
        mattes.depth = {
            asked += 1
            return nil
        }
        let given = mattes.framed(for: plan, sourceWidth: 400, sourceHeight: 300)
        let subject = try #require(given.matte(MaskArea(type: "subject")))
        #expect(subject.sample(0.9, 0.5) > 0.99)
        #expect(given.matte(MaskArea(type: "subject")) === subject, "worked out once")
        #expect(given.matte(MaskArea(type: "people")) == nil)
        #expect(asked == 0, "no mask needs depth, so it is not estimated")
    }

    /// A matte framed the same way again is the one framed before (`FramedMattes`), and its values
    /// are uploaded once (`UploadedMattes`); another framing is worked out anew, and both draw what
    /// a renderer with nothing kept draws.
    @Test func mattesFramedOnceAreKeptForTheRendersAfter() throws {
        let matte = Matte(width: 40, height: 30, values: (0..<1200).map { Float(($0 % 40) * ($0 / 40)) / 1200 })
        let mattes = PhotoMattes(found: { $0 == "subject" ? matte : nil })
        let kept = try Renderer(gpu: gpu)
        func lit(_ state: EditingState) throws -> RenderPlan {
            var lit = state
            try lit.setLocal(name: "subject", settings: ["mask": ["area": ["type": "subject"]], "settings": ["LocalExposure2012": 0.8]])
            return self.plan(lit, width: 400, height: 300)
        }
        let plan = try lit(state { $0.crop.angle = 3 })
        let source = ImageSource(chart(width: 400, height: 300))
        let (first, made) = try countingResources { try kept.picture(plan, source: source, maxEdge: 0, mattes: mattes) }
        #expect(first.pixels == (try Renderer(gpu: gpu).picture(plan, source: source, maxEdge: 0, mattes: mattes)).pixels)
        #expect(kept.framedMattes.count == 1)
        let (again, reused) = try countingResources { try kept.picture(plan, source: source, maxEdge: 0, mattes: mattes) }
        #expect(again.pixels == first.pixels)
        #expect(kept.framedMattes.count == 1, "framed once")
        #expect(reused.buffers == made.buffers - 1 && reused.uploaded < made.uploaded, "the matte's values not uploaded again")

        let flipped = try lit(state { $0.crop.flipHorizontal = true })
        let turned = try kept.picture(flipped, source: source, maxEdge: 0, mattes: mattes)
        #expect(kept.framedMattes.count == 2)
        #expect(turned.pixels == (try Renderer(gpu: gpu).picture(flipped, source: source, maxEdge: 0, mattes: mattes)).pixels)
        #expect(turned.pixels != first.pixels)
        kept.letGo()
        #expect(kept.framedMattes.count == 0)
    }

    @Test func depthIsShownAsGreys() throws {
        let depth = Matte(width: 2, height: 1, values: [0, 1])
        let picture = Renderer.depthPicture(depth, width: 4, height: 2)
        #expect(picture.width == 4 && picture.height == 2)
        #expect(pixel(picture, 0, 0).r == 0 && pixel(picture, 3, 1).r == 255)
        #expect(pixel(picture, 1, 0).r == 64 && pixel(picture, 1, 0).a == 255)
    }

    @Test func aPictureNotDrawnIsRefused() {
        #expect(throws: GPUError.self) { try Renderer.checkDrawn(Data(count: 16 * 16 * 4), width: 16, height: 16) }
        #expect(throws: Never.self) { try Renderer.checkDrawn(Data(repeating: 255, count: 16 * 16 * 4), width: 16, height: 16) }
    }

    // MARK: Helpers

    func crop(_ picture: RenderedPicture, _ rect: PixelRect) -> Data {
        var out = Data()
        for row in rect.y..<rect.maxY {
            let start = (row * picture.width + rect.x) * 4
            out.append(picture.pixels[start..<(start + rect.width * 4)])
        }
        return out
    }

    func pixel(_ picture: RenderedPicture, _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        let at = (y * picture.width + x) * 4
        let p = picture.pixels
        return (Int(p[at]), Int(p[at + 1]), Int(p[at + 2]), Int(p[at + 3]))
    }
}
