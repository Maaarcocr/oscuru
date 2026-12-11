# The rendering pipeline

How a photo goes from sensor data to the picture on screen once Oscuru renders it with its own code instead of Core Image and `CIRAWFilter`. The same code runs on every platform. Three pieces of work share this document as their contract:

- **The maths** (`OscuruCore`): every stage below as plain Swift, fitted to Lightroom Classic where Lightroom has the control. `RenderPlan` and the CPU reference renderer are the specification.
- **The RAW developer**: from a raw file to scene-linear ProPhoto RGB (stage 1).
- **The GPU renderer**: runs a `RenderPlan` on the GPU, with shaders written once (WGSL) and run on Metal now and Vulkan later. It must match the CPU reference within each stage's tolerance.

Settings are Camera Raw's own (`Develop.swift`). Each slider sits at the stage where Lightroom applies it. Where the effect was measured, the order below is the one in Lightroom's renders.

## Working space

From stage 2 to stage 9 colours are linear ProPhoto RGB (ROMM primaries, D50 white), 32-bit float, not clipped. Values above 1 are kept until the tone curve. This is Camera Raw's working space, so its tables and the fitted models apply without conversion.

## Stages

1. **Raw development**: from the file to a scene-linear image.
   - Unpack: the core's DNG reader, or LibRaw for other makers' raw formats.
   - Linearize: black level, white level, linearization table.
   - DNG opcode lists 1 and 2, among them lens shading gain maps.
   - Demosaic.
   - DNG opcode list 3: WarpRectilinear (distortion) and FixVignetteRadial. These run when `LensProfileEnable` is on, or always where the file says they must.
   - White balance and camera colour:
     - `Temperature` and `Tint` give a camera neutral.
     - ColorMatrix and ForwardMatrix are interpolated between the file's two illuminants for that white.
     - Calibration (`RedHue`…`BlueSaturation`) adjusts the primaries here, as in Camera Raw.
     - The result is ProPhoto, D50.
   - Highlight reconstruction where channels clip.
   - Noise reduction (`LuminanceSmoothing`, `ColorNoiseReduction`), on linear data.
   - Baseline exposure, from the file.

   Out: a scene-linear ProPhoto image with its size, the lens geometry still to apply, and the file's facts.

2. **Exposure**: `Exposure2012` as a gain of 2^EV in scene light.
3. **Profile**: Oscuru's fitted Adobe-Color-like base.
   - A hue/saturation map, an analytic model with fitted parameters.
   - `ShadowTint`.
   - Exposure comes before this map, as Lightroom does it.
4. **Global tone, adaptive and spatial**: `Highlights2012`, `Shadows2012`, `Clarity2012`, `Texture`, `Dehaze`.
   - These are computed on a base/detail split of luminance, so they need neighbourhoods. They are the only spatial stages before the tone curve.
5. **Tone curve to display**: the fitted base tone curve with its highlight shoulder, together with `Contrast2012`, `Whites2012` and `Blacks2012` as fitted point curves.
   - Contrast and Whites+ adapt to the image's own statistics (measured on a small preview), so they are point curves whose parameters depend on the image.
   - From here values are display-referred, 0 to 1.
6. **Creative profile**: a preset's own `RGBTable` and `LookTable` (`CreativeProfile.swift`), at its amount. This is where Camera Raw applies them: after the base tone curve.
7. **Point colour**, in Lightroom's measured order:
   1. `Saturation`
   2. HSL (`HueAdjustment*`, `SaturationAdjustment*`, `LuminanceAdjustment*`), on HSV of linear ProPhoto, with the fitted range centres
   3. `Vibrance`
   4. point curves: parametric, then RGB (hue-preserving), then red, green and blue
   5. colour grading
   6. with `ConvertToGrayscale`, the gray mixer (`GrayMixer*`) in place of HSL

   All are per pixel, so they collapse into one 3D table whenever no local adjustment needs them separately.
8. **Local adjustments**: each one's settings are applied at the stage where their global counterpart sits, weighted by its mask:
   - local exposure, white balance, highlights, shadows, clarity, texture and dehaze at stages 2–5;
   - local curves, HSL, grading and toning at stage 7.

   Masks are computed once, on the image after stage 3 (or on the original when `measure` is "original"). Subject, people and depth come from the shared models.
9. **Detail**: `Sharpness` (with radius, detail and masking when they come in) and local `LocalSharpness`.
10. **Geometry**: one resampling that combines lens distortion (profile and `LensManualDistortionAmount`), perspective and Upright, straightening, crop, rotation and flips.
    - It is applied to the full-resolution image once, at the end of the spatial stages.
    - Masks are positioned in its output frame, as they are today.
11. **Effects**:
    - `PostCropVignetteAmount`, with midpoint, feather, roundness and style, on the cropped frame;
    - `GrainAmount`, `GrainSize`, `GrainFrequency`;
    - Oscuru's halation.
12. **Output**: ProPhoto to the destination (Display P3 for screen and HEIC, sRGB for JPEG when asked), with gamut mapping and encoding.

## Contract between the three

- `OscuruCore` turns an `EditingState` into a `RenderPlan`: the ordered stages, each with its parameters and any tables, in this order. The plan is pure data (`Equatable`, `Codable`), so tests can compare plans, and either renderer can run one.
- `ReferenceRenderer` (CPU, Swift, float) runs a plan on a small image. It is slow on purpose, and it is the specification. Golden tests run it on Linux against synthetic charts kept in the repository. On the calibration PC, the same code is compared with Lightroom's renders, which never enter the repository.
- The GPU renderer runs the same plan. Each stage has a tolerance (ΔE2000 on the charts) that the GPU must meet against the reference, stage by stage and end to end.
- The RAW developer produces stage 1's output for a file and a plan. The CPU reference has a slow demosaic, so the developer is checked against it on crops, and against `CIRAWFilter` and Lightroom on whole files.
- Tests and the repository never contain Adobe's tables, Adobe's renders or test photos that are not ours.
