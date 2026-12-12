# Handoff: what's left on PR 16

Written 2026-12-12, when the work stopped on Marco's request. PR 16 (`claude/project-thread-8a1d0j`) holds everything: preset import, the fitted base, the own GPU renderer (`OscuruGPU`) and the own RAW developer (`OscuruCore/Raw` + `OscuruRaw`). The renderer and decoder branches are fully merged. CI on the branch was green on 62aea9a; core tests pass on d79dd3d (320, 2 skipped).

The contract between the parts is `docs/pipeline.md`, with `RenderPlan` and `ReferenceRenderer` (the CPU reference) as the spec. The GPU renderer must match the reference within the ΔE2000 tolerances in its tests; stage 1 must equal the reference developer's block average at 1/k.

Calibration tooling never goes in this repo (Marco's rule). It lives in the project files (`lightroom-tools/`, `raw-tools/nr-fit/`) and on the PC "eolo" under `C:\Users\marco\oscuru-calibration`. Test photos, Adobe data (look XMPs, tables, renders, cubes) and fit outputs never go in git.

## Where validation stands

Mean ΔE00 over 914 Lightroom renders of 14 baseline photos with presets applied, ours against Lightroom Classic 16.0.1:

| Commit | All | Notes |
|---|---|---|
| f6ccbc0 | 4.77 | |
| 349fd19 | 4.59 | local Temperature/Tint on display light, stage-1 highlights |
| 878ac10 | 4.48 | with Lightroom's own AI mattes (AI masks are then at the floor) |
| 62aea9a | 4.50 | fitted vignette, look sliders, B&W refit |
| 62aea9a + adaptive tone (item 1) | 4.46 | B&W 5.64 → 4.68, Color 4.84 → 4.08 |

The floor (the baseline render with no preset) is 3.50. Most of what's left above it is per-camera hue in the base (one photo per camera model, so it can't be fitted without per-camera charts) and sharpening.

## What's left, in order

### 1. Adaptive tone: Highlights and Shadows follow the picture's key

Measured on eolo, not yet in the code. Lightroom's Highlights and Shadows depend strongly on the photo. On the coarse tier of the adaptive-tone stage, with `CL` its log2 luminance (each ≥ −20) and m = log2 0.18:

- key = mean(CL); p90 = sorted(CL)[⌊0.9 (n − 1)⌋]
- midH = m + 0.75 (p90 − m − 1.5); midS = m + 0.5 (key − m)
- delta += 1.5 · highlights · smoothstep(midH − 2, midH + 5, base)
- delta += 1.5 · shadows · (1 − smoothstep(midS − 3, midS + 0.375, base))

These replace today's fixed smoothstep(m − 1, m + 2.5) and (m − 4, m + 0.5) in `ReferenceRenderer.adaptiveTone`. Put it in a `ReferenceRenderer.adaptiveMiddles(_ coarseL:)` helper, add a unit test (a flat field at m gives midH = m − 1.125, midS = m), and a sentence in pipeline.md step 5.

It was held back because the GPU renderer must mirror it in the same change: the renderer needs the coarse tier's mean and 90th percentile of log2 luminance (a reduction, like the levels measurement in `ranks.wgsl`/`levels_*.wgsl`) before the adaptive-tone kernel, then the two centres as uniforms. Its GPU test against the reference covers the rest. Risk: the percentile must be the same rank on both sides or tiles drift; it comes from the proxy, so tiles stay bit-identical.

### 2. Grain

Measured on eolo, not tuned. Ours is 3.5 to 4 times too strong, finer, and too peaked in the midtones. Mean std of the grain field in L*, by baseline band 0–25 / 25–50 / 50–75 / 75–100, Heavy preset over 14 photos: Lightroom 2.2 / 2.3 / 2.1 / 1.6, ours 4.9 / 8.7 / 8.4 / 4.0 (Light and Medium have the same shape). Lag-1 autocorrelation: Lightroom 0.14 to 0.17, ours 0.00 to 0.05 (our cell is under 1 px).

Starting point: strength × 0.25, (4e(1−e))^0.25 in place of 4e(1−e), cell at least about 1.5 px. Score it statistically (std by band and autocorrelation), not by ΔE, since grain is random. The grain sweep renders on eolo (01–03) are uncropped and don't match the baselines' size; render new ones on the cropped baselines. Change reference and GPU together.

### 3. Sharpening

Part of the 3.50 floor. Fit `Sharpness`, `SharpenRadius`, `SharpenDetail`, `SharpenEdgeMasking` the same way as the other single-slider fits (render a slider grid, fit, regenerate `FittedModelParameters.swift`). Reference and GPU together.

### 4. Smaller residuals (only if worth it)

- Lightening vignette (positive amount) is approximate; Spring SP01 is the worst at 6.57.
- Shadows' worst photos are 03, 13 and 09 (item 1 helps).
- Local Temperature 5.32, Tint 4.90.
- Clarity: eolo found no change that helped.
- A highlight shoulder was tried and made it worse.

### 5. Stage 1 (RAW developer) follow-ups

State at 6def3d0 (branch `claude/project-thread-pfd36p`): DNGs, Bayer and linear, develop on the GPU (`OscuruRaw`) as the reference (`OscuruCore/Raw`) does; at 1/k with k even, noise reduction runs at a working scale (pipeline.md, stage 1); Lightroom's noise sliders map through fitted curves (`NoiseReduction.Parameters.Fitted`; fit loss over 25 settings 0.39, was 1.37). Local tools and fit results: `raw-tools/nr-fit/local-harness-2026-12-12/` in the project files (README there).

In order:

1. **Noise reduction speed**, the open problem. CI Mac on d79dd3d and 6def3d0, noise reduction 25 against Core Image: Bayer 13 MP full screen 5.0 to 5.9×, export 7.4 to 8.0×; ProRAW 49 MP full screen 7.8 to 8.2×, export 18 to 24×. Without noise reduction stage 1 is 0.9 to 2× Core Image. Core Image reduces noise on the made-up Bayer files at almost no cost, and does none on ProRAW. Done: previews reduce at a working scale (full screen 10.5× → 5.9×); the 5 × 5 steps read their taps from workgroup memory, and each level works its local means out itself (1.66× on lavapipe; on the CI Mac the tiles alone changed little). Next: real-device numbers first (the TestFlight speed test; the CI Mac is a VM without GPU timestamps). Then fewer passes (fold each level's gain step into the next level's edge step: 4 of the 18 passes a work area), half floats where the reference tests allow, and not developing the whole picture twice when the white balance changes (the small picture's parts develop it again). Risk: a change to the method itself must change the reference and be refitted. Check first: `noise_luma_end` took 236 ms in the one-at-a-time profile on d79dd3d (negligible before), maybe an artefact of that profile.
2. **Colour Smoothness refit.** Its knots are an earlier fit's moves carried onto the refitted base (loss at 0, 25, 75, 100: 0.47, 0.58, 0.82, 0.97). Rerun the last line of `run-fits5.sh` with the harness, then `apply.py`. Needs only Marco's DNGs and the band ratios in the project files, not eolo.
3. **Previews of very noisy dark photos.** With the fitted (stronger) luminance mapping, a dark room at ISO 3200 at 1/2 is up to p99 19.8 ΔE00 off the full-size reduction once brought to a normal exposure (was 5.8), p99 2.4 as developed. Re-measure with `NoisePreviewLocal` on the final mapping (pipeline.md's figures predate the colour refit). If it stays, consider full resolution (w = 1) above some noise level, at a speed cost.
4. When the decoder's highlight reconstruction is the only one, remove `FittedModel.reconstructHighlights` from `FittedModel.profile` (reference path only; the app already uses stage 1's).
5. Non-DNG raws (ARW, CR3, NEF…) still go to CIRAWFilter, including their embedded lens data. Out of scope until a reader for each.

### 6. Renderer follow-ups (none block the PR)

- Real-device speed numbers from the TestFlight build (Settings → Diagnostics → speed test). CI Macs are virtual and move 20 to 50% between runs.
- The fitted point-colour model could run on the GPU once its fit settles; the plan is already 4 ms with the cube cache.
- If banding shows in vignetted skies, soften the top of the display → scene inverse used by the vignette (it magnifies input differences about 100× near white).

### 7. Validate against built-in presets, then ship

- Render about 40 of Lightroom's built-in presets on eolo on the baselines and score them with the validation tool (below). This is the end-to-end check of the importer on presets we didn't fit on.
- Then mark PR 16 ready, merge, and ship a TestFlight build (through putia-app's release branch; ask Marco first). Marco asked for that TestFlight build before Reflex/QuickJS starts.
- After that, as Marco asked: the Reflex-style work with the QuickJS swap, and baked linear DNG export.

### Not planned

- Creative looks rendered by name without their tables (only the 19 B&W ones are).
- Upright.
- Depth range masks can't be measured (no test raw carries a depth map).

## Lightroom trial

Marco must cancel the Lightroom plan trial by 2026-12-16 or be charged. Do it only after the renders items 2, 3 and 7 need are done, or accept losing them. Lightroom is still open and idle on eolo; closing it normally is fine.

## Resuming the eolo runs

eolo is reached by Remote Control in `C:\Users\marco\Programming`. It can't read the project files folder, so tools are pasted to it as text. Routine work there (downloading Marco's shared test files, rendering, fitting) needs no sign-off from Marco.

Under `C:\Users\marco\oscuru-calibration`, none of it in git:

- Fits: `out/fit/*.json`, collected into `out/fit/params.json` by `py -3.12 -c "import model; model.build()"` in `tools/lightroom/fit`. Backups: `mono.json.baked`, `tone_levels.json.unsmoothed`, `tone_levels.json.smoothed`. Vignette: `vig_measure.npz`, `vignette.json`. Look sliders: `out/fit/look_sliders.json`.
- Fit scripts: `tools/lightroom/fit` (`model.py`, `fit_*.py`). In `fit_vignette.py`, keep the module-level code inside `main()`.
- Swift generators, in `tools/lightroom/swift`:
  - `py -3.12 gen_params.py <OscuruCore>/FittedModelParameters.swift`
  - `py -3.12 gen_tests.py <Tests>/FittedModelTests.swift`
  - `py -3.12 gen_tone_tests.py <Tests>/FittedToneLevelsTests.swift`
  - tests: `MSYS_NO_PATHCONV=1 wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/marco/oscuru-calibration/tools/lightroom/swift/wsl_test.sh Fitted`
- eolo pushes fitted code to `claude/fitted-model` (at 9fc05ef, merged). Merge it into PR 16; never overlay single files from it (that once reverted the local-exposure table).
- Renders: Lightroom open (the plugin auto-loads), then `run.py full` (skips finished renders), then `run.py cubes`. Queue is empty (8275 jobs, all rendered). To stop a run, quit Lightroom. The Riot/League client blocks computer-use clicks.

Validation of oscuru commit C on the 914 (Git Bash):

```
git -C C:/Users/marco/Programming/oscuru-fitted-model archive -o C:/Users/marco/oscuru-calibration/tools/validate/ref.tar C ios/Packages/OscuruKit
MSYS_NO_PATHCONV=1 wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/marco/oscuru-calibration/tools/validate/build_sh2.sh
```

- Always give `-o` an absolute path.
- `build_sh2.sh` copies `FittedModelParameters.swift` from the oscuru-fitted-model worktree (drop that line to use C's own) and applies `patch_sh.py`, which only adds environment knobs (`SH_*`, `GR_*`); with none set it's the original code.
- Copy `work/jobs_v2.json`, set its `outDir` to `/mnt/c/.../work/renders_X`, then:

```
MSYS_NO_PATHCONV=1 wsl -d Ubuntu-24.04 -- bash -c "cd ~/validate && ./.build/release/validate /mnt/c/Users/marco/oscuru-calibration/tools/validate/work/jobs_X.json"
```

- Score in `tools/validate`: `RENDERS=renders_X CSV=validation_X.csv py -3.12 compare.py`. Latest: `validation_62aea9a.csv` and `validation_62aea9a_sh.csv` (with the Shadows/Highlights knobs).
- Lightroom's exact AI mattes: `tools/validate/work/mattes` (old ones in `work/mattes_old`).
- Single-slider XMPs: `work/xmp`, jobs `jobs_sl.json`, scored by `sl_ours.py` and `sweep_sh.py`.
- Build only from the integration tip (PR 16's branch).

Noise reduction fit: the tool's master copy is `raw-tools/nr-fit/NoiseFitTool.swift` in the project files (dump mode `NOISE_FIT_DUMP=1`), pasted to eolo to run. Copy the fit binary per run and record its commit: a binary built before a code change fits the old code.

## Testing

- Core: from `ios/Packages/OscuruKit`, `swift test --skip OscuruGPUTests --skip OscuruRawTests`.
- GPU and RAW GPU on Linux: `apt-get install -y mesa-vulkan-drivers`, `scripts/fetch-webgpu.sh`, then `swift test --filter "OscuruGPUTests|OscuruRawTests"` (lavapipe).
- After PhotoAPI changes, `UPDATE_API_DOCS=1`. Strings: `python3 scripts/check-strings.py`.
- The CI `speed` job prints Oscuru against Core Image and CIRAWFilter.
