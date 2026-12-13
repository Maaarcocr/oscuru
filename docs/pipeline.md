# The rendering pipeline

How a photo goes from sensor data to the picture on screen using Oscuru's engine. The GPU and CPU reference share a render plan. Three pieces of work share this document as their contract:

- **The maths** (`OscuruCore`): every stage below as plain Swift, fitted to Lightroom Classic where Lightroom has the control. `RenderPlan` describes which operations to run.
- **The RAW developer**: from a raw file to scene-linear ProPhoto RGB (stage 1).
- **The GPU renderer**: runs a `RenderPlan` on the GPU, with shaders written once (WGSL) and run on Metal now and Vulkan later. Judge image quality against Lightroom Classic exports. Both implementations share fitted data and can make the same mistake.

Settings are Camera Raw's own (`Develop.swift`). Each slider sits at the stage where Lightroom applies it. Where the effect was measured, the order below is the one in Lightroom's renders.

## Working space

From stage 1's output to the tone curve, colours are linear ProPhoto RGB (ROMM primaries, D50 white), 32-bit float, not clipped. Every intermediate between stages, after the tone curve too, is 32-bit float: with half floats, dehaze beside a hard edge followed by a log curve was measured 1.9 ΔE00 off. Values above 1 are kept until the tone curve. This is Camera Raw's working space, so its tables and the fitted models apply without conversion.

## Stages

`RenderPlan.swift` holds each stage's parameters; `ReferenceRenderer.swift` gives each one's exact maths. This list says what each is for.

1. **Raw development** (`RenderPlan.RawDevelopment`): from the file to a scene-linear image.
   - The core reads DNGs. [LibRaw 0.22.3](https://www.libraw.org/download) supplies the active sensor sites for supported single-image Bayer files from other cameras. The build uses its unpack-only object list, without its image processing pipeline. An unsupported sensor, non-square pixels, missing white balance or incomplete calibration lets the iPhone try its original RAW decoder. An embedded preview is never passed to the shared RAW developer.
   - Rendered images enter through `RasterSource`. The host supplies extended linear sRGB, premultiplied RGBA16F in storage order, with orientation separate. The shared shaders map EXIF orientation, average edge blocks, convert colour and apply an edge-aware luminance and chroma filter. Its result can differ from previous versions on rendered photos.
   - Linearize: black level, white level, linearization table.
   - DNG opcode lists 1 and 2, among them lens shading gain maps.
   - Demosaic, or the merge of a shot's kept frames (`frames.way`). Each of the plan's `areas` is another way, developed by its own call the same way and at the same size.
   - Lens corrections: the file's own vignetting always applies, in full and unscaled, whatever `lensProfileEnable` says: every gain map in opcode lists 2 and 3 and FixVignetteRadial (measured: Lightroom applies an iPhone DNG's own opcode vignetting with the lens profile on or off, and no Camera Raw setting scales it). Only the file's lens geometry follows `lensProfileEnable`: lateral chromatic aberration (red and blue moved onto green) is applied here, and the shared distortion (WarpRectilinear) is only reported, for the geometry stage, so that every photo is resampled once. A file with a required opcode this stage can't apply is not developed here.
   - White balance: `asShot` uses the file's own neutral exactly; otherwise kelvin and tint give a camera neutral. ColorMatrix and ForwardMatrix are interpolated between the file's two illuminants for that white.
   - Calibration (`redHue`…`blueSaturation`): a 3×3 on white-balanced camera RGB that moves the camera's own primaries in hue and saturation, then puts white back. Its constants are fitted.
   - Highlight reconstruction where channels clip.
   - Noise reduction (luminance smoothing with detail and contrast, colour with detail and smoothness), on linear data.
   - Baseline exposure, from the file.
   - ProRAW's ProfileGainTableMap (DNG 1.6, tag 52525) is applied here, after baseline exposure, as the DNG specification describes (measured: without it a ProRAW's shadows come out 0.9–1.0 stop darker than Lightroom's).
   - A camera unpacker's valid recommended inset becomes the default crop. The surrounding active sites still contribute to demosaic. A camera that supplies both dimensions and neither origin uses a centred inset.
   - The embedded profile travels to the plan. A valid ProfileToneCurve and its BaselineExposureOffset take the place of the generic camera response in stages 3, 4 and 6. HueSatMap and LookTable tags remain unapplied.

   Out: scene-linear ProPhoto, upright (the file's orientation applied, its warp reported in upright terms), Y = 1 a neutral at the sensor's clip point, and the file's facts.

   `RawFacts.photoDefaults` sets the starting edit. Fresh Bayer phone imports use ISO-dependent luminance smoothing and edge masking. Linear phone files start without luminance smoothing. RAW files start with colour smoothing and sharpening. These are editable settings. They never enter a captured frame or a merge. Explicit zeroes in an earlier edit still disable these operations.

   The developer checks reported variance against samples in several signal bins before trusting a NoiseProfile. When both noise controls are on, the last reconstruction step returns a bounded share of the retained brightness detail to the two colour differences. Sensor variance limits the correction in deep shadows. This requires no extra texture reads.

   At 1/k (the geometry stage's blocks), the output is the full-size output averaged in k × k blocks from the upright picture's corner, except for noise reduction. With k even it is made at a working scale w, 4 when 4 divides k and 2 otherwise, on the white-balanced picture averaged in w × w blocks of the active area that nest in the development's blocks: the fine levels whose taps are at least a block apart (from level log₂ w on, at spacings 1, 2… there, without the finest Bayer step), and the coarse levels on a small picture made from the working one, with noise tables measured at each scale. What it takes from a block is taken from each of the block's pixels, before opcode list 3 and colour. With k odd, and at k = 1 (exports, 1:1 views, validation), it works on every pixel. For half- and quarter-size previews of a negative with green signal-to-noise below eight, the reduction also runs on every pixel. The signal is the mean in the median green bin from the sensor survey. This choice is independent of white balance, region and tile size.

   On three iPhone DNGs at Luminance 25 and Color 25, we compared those two preview sizes with the full reduction averaged to the same size. After scaling both to a median green of 0.18 and clipping negative values, the ISO 3200 room went from p99 ΔE00 of 22.76 and 13.89 to zero. The ISO 640 room and ISO 200 window kept the faster block reduction and measured p99 at most 1.19.

2. **Geometry**: one resampling, from each output pixel to a place in the developed image: crop, quarter turns, flips and straightening, perspective and Upright (one homography), manual distortion, then the file's own WarpRectilinear as stage 1 reports it. The source is averaged in k × k blocks, k the smallest power of two at least half the source pixels an output pixel spans (1 when it spans two or fewer), so that an output pixel spans one to two blocks; then sampled with Catmull-Rom weights.
   - It comes first so that every later stage, masks included, works in the output frame: a radius means the same in a preview and an export, and a mask drawn on what the person sees lands where they drew it.
   Lens vignetting (`VignetteAmount`, `VignetteMidpoint`) is a gain taken with the sample, at its radius in the frame before manual distortion.
   Frame areas (`plan.areas`): each area's developed image goes through the same resampling, and is laid over the framed picture by its mask (`masks[area.mask]`, after the local adjustments' masks), later areas over earlier ones. Masks are measured on the framed picture without the areas.
3. **Exposure** applies `Exposure2012` as a gain of 2^EV in scene light. A RAW adds the embedded offset when using the file's tone curve, otherwise the fitted default exposure for the EXIF Make. Local exposure raises a gain to the mask's weight. Local Temperature and Tint follow the tone curve.
4. **Profile** applies two fitted hue/saturation maps for RAW files without their own tone response. On noisy Apple Bayer files the second map and its matching curve interpolate in reciprocal temperature between a warm fit at 2856 K and the original fit at 3600 K. The capture's white balance and noise at middle grey limit the warm fit. Changing white balance can fade that correction out but cannot apply it to a daylight capture. Interpolation happens once per plan. Rasters and files using their embedded curve skip these two maps. All three paths support `ShadowTint`.

   An embedded curve must have strictly increasing inputs from 0 to 1, nondecreasing outputs within 0…1 and a finite offset within ±16 EV. Failure rejects the whole pair. The file's baseline exposure and gain table still run once in stage 1. This keeps ProRAW shadows from receiving both tone treatments.

   Hue becomes undefined at grey. In **each** fitted map the log value gain at zero saturation must be exactly zero for every hue. Bilinear interpolation then takes the brightness correction smoothly to zero as colour disappears. Otherwise small variations left by RAW noise reduction can turn into visible patches of light, even in black and white. The fit also anchors the fully saturated edge to measurements of bright colours and penalises differences between neighbouring nodes, including across red at 360°. Both renderers use the same fitted numbers.

   When recalibrating, run `refit_profile_maps.py` in the private calibration tools after fitting the curves. It regenerates the coefficients and independent Python reference cases. Check `RawProfileTests` and the GPU chart as well as the Lightroom comparisons. A good mean colour error can hide a brightness jump or a reversal in a sparsely sampled part of the map.
5. **Adaptive tone**: `Highlights2012`, `Shadows2012`, `Clarity2012`, `Texture`, `Dehaze` and their local counterparts, on a base/detail split of log luminance. Highlights follow the coarse tier's 90th percentile of log₂ luminance (zero-based rank ⌊0.9(n − 1)⌋) and shadows its mean, both measured once for the frame before the guided filter.

   Negative global Highlights and positive global Shadows can both reach into the midtones in dim, colourful Bayer scenes. Their responses were measured separately and in combination. The capture's noise at middle grey, mean saturation, highlight headroom and the distance between the 90th percentile and mean log luminance control their strength. The statistics come from the same frame histogram for every tile. A local mask alone never triggers the frame-wide term.

   With colour noise reduction off, noisy chroma can inflate the saturation estimate. In a high-contrast frame, spare the deep shadows some of the extra darkening. The measured change is strongest between colour reduction 0 and 1. The transition uses the guided base, so it follows regions rather than individual noisy pixels. Bound its slope against the two global adjustments to prevent tonal reversals. When colour reduction is enabled, compare colour detail against the noisiest channel as the local signal approaches black. This changes the decision to retain detail, leaving luminance filtering alone.
6. **Tone curve to display**: the base curve normally preserves hue by keeping the middle channel in proportion between the other two. Bright patches on Lightroom’s warm-light charts depart from that rule. Blend the middle channel towards its own curve through the shoulder, in proportion to the warm profile weight. The extremes and neutral axis stay fixed. Level estimates still use the original hue-preserving curve. Then `Blacks2012`, `Whites2012` and `Contrast2012`, in that order (`ToneCurve.levels`), which follow the picture's own levels (measured: Camera Raw's are those of the picture before any slider): `FittedModel.imageLevels` of the sRGB-encoded ProPhoto luminance, clipped to 0…1, of the framed picture on the coarse tier through exposure's global gain and the base curve only (`ReferenceRenderer.pictureLevels`; measured once per render, and the same for the "current" measurement), and `FittedModel.toneLevel` of each pixel's encoded luminance, colour carried by the luminance's ratio (a black pixel becomes a grey). Right after the curve, each local adjustment's Temperature and Tint (`balance`; measured: Camera Raw shifts the rendered colours, and the same gains before the profile miss by 2–4 ΔE00 even refitted): to scene light through the fitted display → scene curve (`toScene`, hue-preserving), its per-channel gains (2^`FittedModel.localWhiteBalanceGains`), back through the inverse (`toDisplay`, hue-preserving), blended in by its mask; that is `FittedModel.exposure` with a gain per channel. Then, before the levels, each local adjustment's Whites, Blacks and Contrast (`localTones`; measured: fixed curves, the same on every picture, `FittedModel.localTone`) are blended by its mask into the curve's output: Blacks then Whites on each channel alike (`channels`), then Contrast hue-preserving (`tone`).
   - Contrast and Whites+ adapt to the image's own statistics (measured on a small preview), so they are point curves whose parameters depend on the image.
   - From here values are display-referred, 0 to 1.
7. **Creative profile**: a preset's own `RGBTable` and `LookTable` (`CreativeProfile.swift`), at its amount, as a cube. A profile's own develop settings (`CreativeProfile.settings`, the sliders Camera Raw keeps in the look) add to the photo's, times its amount, before the plan is made, so they run through the same stages as the photo's own. This is where Camera Raw applies them: after the base tone curve. Lightroom's black and white profiles are the exception: Oscuru renders them by name from its own fit (`FittedModel.monochrome`, its look and amount) inside point colour's grey step, with no tables.
8. **Point colour**, in Lightroom's measured order, as one cube:
   1. `Saturation`
   2. HSL (`HueAdjustment*`, `SaturationAdjustment*`, `LuminanceAdjustment*`), on HSV of linear ProPhoto, with the fitted range centres
   3. `Vibrance`
   4. point curves: parametric, then RGB (hue-preserving), then red, green and blue
   5. colour grading
   6. with `ConvertToGrayscale`, the gray mixer (`GrayMixer*`) in place of HSL; for a RAW, the fitted monochrome treatment (`FittedModel.monochrome`: a default grey mix with the mixer, then the monochrome curve)

   Each local adjustment's curves, HSL, grading and toning are a cube of their own, blended by its mask.
9. **Detail** uses the difference between encoded luminance and its Gaussian blur. `FittedModel.sharpening` maps `Sharpness`, `SharpenRadius`, `SharpenDetail` and `SharpenEdgeMasking` to width, gain, rolloff and threshold. Masking measures variance in the same neighbourhood using the first two moments. The gain falls as edges get stronger. `LocalSharpness` adds its own gain through the mask. Sharpening scales all three channels by the ratio of new to old linear luminance to preserve colour. Softening and local smoothing can still lift pure black.
10. **Effects**: the post-crop vignette (`PostCropVignetteAmount`, `Midpoint`, `Feather`, `Roundness`), Camera Raw's highlight priority style (the only one; its own presets all use it), fitted (`FittedModel.postCropVignette`): over the output frame, each pixel's radius d = hypot(2u, 2v) / √2 (an ellipse that follows the frame, 1 at the corners) picks a value from `Vignette.byRadius`; darkening is a change of rendered exposure (measured), T(2^value · U(x)) through `toScene` and `toDisplay` hue-preserving like local white balance; lightening moves each channel that share of the way to white; Oscuru's halation; `GrainAmount`, `GrainSize` and `GrainFrequency` as deterministic grain. Its spread and cell size follow the output resolution. Both renderers use the same seed, frame coordinates and highlight taper.
11. **Output** converts ProPhoto to the destination primaries (Display P3 for screen and HEIC, sRGB for JPEG when asked), clips each channel independently and encodes. The same conversion to Display P3 serves the range masks. This follows paired Lightroom TIFFs of the same pixels exported in all three spaces.

## Masks

Masks are computed once, after geometry, over the output frame, in the order `Mask` gives: areas joined (strongest wins), intersected (weakest wins), subtracted, inverted, times tone and colour ranges and the depth band, then grown or shrunk (a disc) and snapped to edges.

- Radial, linear, outline and brush areas are data in the plan, evaluated per pixel. Radial and linear alphas follow Camera Raw's measured profiles (`FittedModel.radialMask` over the normalised elliptical radius, `FittedModel.linearMask` along the gradient). Outline and brush edges are soft by ½ erfc of the signed distance over σ, which is a Gaussian blur of a straight edge, so no raster is drawn.
- A radial or linear area in the "sensor" space (`MaskArea.space`, as imported presets place them; measured: Camera Raw stores gradients and radial boxes on the sensor, before orientation and crop) is evaluated at each output pixel's centre carried to the sensor: through the geometry onto the developed image (`ReferenceRenderer.place`), then back by the EXIF orientation stage 1 applied (`RenderPlan.orientation`, `RenderPlan.sensorPoint`). Distances are in the sensor's pixels (the developed image's size, swapped for orientations 5 to 8), and a radial's box becomes Camera Raw's ellipse there (`FittedModel.radialEllipse`; the mask is √(p·C⁻¹·p) through `radialMask`).
- Subject, people, tapped objects and depth are mattes over the output frame from the platform's models. The renderer never runs a model. A subject, people, object or sky area whose model found nothing (no matte, or none of it reaching `ReferenceRenderer.foundMatte`, 0.5) is empty, inverted or not (measured: with no subject, Camera Raw's Background is empty too). Found is decided on the platform's matte over the whole photo, before framing (a subject a crop leaves out is still found, so its Background covers the frame); an object's, made on the framed picture, is decided there.
- Tone and colour ranges and edge snapping are measured on encoded Display P3 of the picture without local adjustments: "current" through every stage up to point colour, "original" through exposure's gain and the base tone curve only.
- A ranked luminance band (`ValueRange.rank`, as Camera Raw's luminance ranges are, measured) is of the luma's rank instead of the luma: the share of the coarse tier's measured picture whose luma lies below it, from its 256-bin histogram (bins of 1/256; each pixel shared linearly between the two bins whose centres it lies between, all in the end bin beyond the end centres) summed to 257 levels and read linearly between them (`ReferenceRenderer.luminanceRanks`, `rank`). Taken from the coarse tier, so every size of a frame gets the same ranks.
- A mask that grows or snaps is worked out on the coarse tier and brought back; snapping comes back as guided-filter coefficients applied to the full-size luma, so its edge is sharp.

## Tiers, tables and tolerances

Agreed with the GPU renderer:

- **Two tiers for spatial work.** The detail tier is the working picture, radii in fractions of its long edge (texture, sharpening, smoothing, soft mask edges). The coarse tier is the stage's input area-averaged to `RenderPlan.proxyEdge` (1024) on the long edge; fields from it come back bilinearly, edge-aware ones as guided-filter coefficients A · I + B (the adaptive tone's base, clarity, dehaze's veil, halation, growing and snapping masks). A frame longer than twice `proxyEdge` takes its coarse inputs from a first pass of the whole plan at exactly twice the coarse tier's size (2 × 2-averaged to it), so a tiled export never needs a full-size pass for them. A preview and an export get the same fields.
- **1D tables** (`RenderPlan.Table`): about 4096 values over a declared encoding (linear range, log₂ with a linear toe for scene light, gamma 1.8, sRGB), linear interpolation.
- **3D tables** (`RenderPlan.Cube`): N³ RGB, red fastest, declared input and output encodings, tetrahedral interpolation with float weights in both renderers. Only after the tone curve, where values are 0 to 1.
- **Plans hold relative units only.** The executor chooses the working resolution and the tiling.
- **Tolerances**, GPU against the reference on the synthetic charts, ΔE2000:

| Stages | Mean | 99th percentile | Max |
|---|---|---|---|
| Per-pixel | ≤ 0.1 | | ≤ 0.5 |
| Spatial | ≤ 0.2 | ≤ 0.6 | ≤ 1.0 |
| End to end | ≤ 0.2 | ≤ 0.6 | ≤ 1.0 |

## Contract between the three

- `OscuruCore` turns an `EditingState` into a `RenderPlan`: the ordered stages, each with its parameters and any tables, in this order. The plan is pure data (`Equatable`, `Codable`), so tests can compare plans, and either renderer can run one.
- For image quality, run the GPU renderer on the calibration PC and score its output directly against Lightroom's exports in the same colour space. Check local errors, gradients and clipped areas as well as mean ΔE2000. Separate new photos from new settings on photos used in fitting. Repeat with the original RAW files to cover development as well as the preset pipeline.
- The GPU test `nearlyNeutralLightMatchesLightroom` checks the measured lightness of a grey ramp in colour and monochrome. It also checks the spread across each strip as hue varies, so a good average cannot conceal banding.
- `ReferenceRenderer` (CPU, Swift, float) runs plans on small synthetic images. Stage tests use it to isolate implementation errors. Agreement alone says nothing about the accuracy of the shared fit.
- The RAW developer produces stage 1's output for a file and a plan. The CPU reference has a slow demosaic, so the developer is checked against it on crops, and against `CIRAWFilter` and Lightroom on whole files.
- Tests and the repository never contain Adobe's tables, Adobe's renders or test photos that are not ours.
