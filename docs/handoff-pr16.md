# PR 16 handoff

Updated 2026-12-12. PR 16 merged at `ac14b8d`. Its branch already contained decoder tip `6def3d0` when this round began (`96dc75f~2`), as well as renderer `95df8f2` and fitted model `9fc05ef`. No further decoder merge is needed. Use `git merge-base --is-ancestor 6def3d0 HEAD` to check.

[The pipeline](pipeline.md) specifies how the parts fit together. `RenderPlan` and `ReferenceRenderer` are the CPU specification. Check the GPU against the reference and tiles against the whole frame. Stage 1's working-scale noise reduction is the documented exception to full-size block averaging.

## What changed since the first handoff

- Highlights follow the frame's coarse 90th percentile and Shadows its mean log luminance. Both renderers use the same zero-based rank. The GPU selects the four bytes of positive luminance in order, keeping the measurement on the device.
- Grain uses the cropped baselines for calibration. On 14 pictures, Heavy's mean high-pass standard deviation in L* across four bands (0–25, 25–50, 50–75, 75–100) went from 4.9 / 8.7 / 8.4 / 4.0 to 2.27 / 2.36 / 2.08 / 1.48. Lightroom measured 2.22 / 2.28 / 2.07 / 1.59. Lag-one correlation is 0.136 against 0.141. Use these statistics for grain since the random patterns differ.
- Sharpening uses fitted amount, radius, detail and edge masking in both renderers. The measurements used four cropped 1024 px photos and three native-resolution crops.
- Stage 1 owns highlight reconstruction. Colour noise smoothness was refitted at 0, 25, 75 and 100. The first chroma pass now reads the luminance correction directly, saving one GPU pass per scale. The effect on iPhone latency still needs measurement.
- Half- and quarter-size previews keep full-resolution reduction on very noisy negatives. For the ISO 3200 room at a median green of 0.18, p99 ΔE00 against the averaged full reduction dropped from 22.76 and 13.89 to zero. This costs more on such pictures. Both brighter examples kept the fast path (p99 ≤ 1.19).

## Validation against Lightroom Classic 16.0.1

The local validator imports the presets and runs the Swift reference renderer on prepared camera RGB for 14 photos at 1024 px. It measures the mean of per-picture mean ΔE00. This comparison excludes decoding and device performance. The reference harness lacks the app's live AI masks. Camera colour and mask differences contribute to residual error.

| Run | Comparisons | Mean ΔE00 |
|---|---:|---:|
| Original set at `f6ccbc0` | 914 | 4.77 |
| Original set at `349fd19` | 914 | 4.59 |
| Original set at `62aea9a` | 914 | 4.50 |
| Same set after this round | 914 | 4.43 |
| 40 additional built-in presets × 14 photos | 560 | 4.34 |
| No preset, included in the original set | 14 | 3.50 |

On the original set, B&W went from 5.64 to 4.68, Color from 4.84 to 4.08, and Grain Heavy from 5.76 to 4.12. All 560 additional comparisons completed. The importer reports unsupported settings, including Glow in Glow Sheer. The worst mean on the additional set was Portraits Group PG07 (7.86). Lightening vignettes and local white balance remain approximate. Earlier experiments with clarity and a second highlight shoulder did not help.

## iPhone measurements

The [performance review](app-performance-review.md) compares builds 77 and 78 and records work since the last phone run. On build 78, noise reduction took 17–35% less time. Edited previews took longer. Core Image reports no support for either ProRAW noise control in this test, so its ProRAW timings cannot establish noise reduction parity.

TestFlight 1.0.4 on the Apple A20 Pro GPU (Metal). Times are median milliseconds for the synthetic pictures in builds 76–78. The in-app speed test was retired after [PR 19](https://github.com/Maaarcocr/oscuru/pull/19). The Core Image column is from the same run as build 77 (`5ae1052`). Use these as the baseline for the next device test.

| Picture | Build 76 | Build 77 | Core Image |
|---|---:|---:|---:|
| Edited model image, 1024 px | 21.1 | 17.4 | 6.1 |
| Edited conversation card, 1400 px | 27.6 | 23.0 | 10.7 |
| Edited full screen, 2048 px | 41.6 | 37.3 | 28.8 |
| Edited style tile, 360 px | 3.0 | 2.7 | 2.9 |
| Bayer 13 MP, white balance | 22.4 | 18.7 | 23.1 |
| Bayer 13 MP, white balance and noise reduction 25 | 127 | 104 | 23.1 |
| Bayer 13 MP, export with noise reduction 25 | 350 | 317 | 37.5 |
| ProRAW 49 MP, white balance | 59.1 | 11.6 | 39.4 |
| ProRAW 49 MP, white balance and noise reduction 25 | 399 | 269 | — |
| ProRAW 49 MP, export with noise reduction 25 | 1210 | 960 | — |

Core Image reported support for both noise reduction controls on the Bayer file and neither on the linear ProRAW file. Compare the last two rows between Oscuru builds only. The per-kernel profile runs separately from the wall-clock timings.

## Release and follow-up

- Internal TestFlight 1.0.4 (78) includes Oscuru’s GPU renderer and RAW developer. The subsequent changes require a separate build for device testing. The Lightroom renders needed for this work are complete. **Marco needs to cancel the Lightroom trial by 2026-12-16 to avoid a charge.**
- Compare real imports, edited previews and saves on the same iPhone after renderer changes. Keep both versions of each output for comparison.
- Use device numbers to decide on fusing more gain and edge passes, half precision where tolerances allow, or sharing development across white-balance changes. If the algorithm changes, update the reference and refit. Moving point colour to the GPU and softening the vignette inverse in banded skies are optional follow-ups.
- Supported non-DNG Bayer files now use LibRaw for unpacking. The iPhone retains CIRAWFilter for unsupported cameras. Upright, creative looks by name without tables (except the 19 B&W looks), and measuring depth ranges without suitable samples are outside this work. The [Reflex and QuickJS proposal](reflex-plan.md) and baked linear DNG export are separate follow-ups.

## Reproducing the measurements on eolo

Keep calibration tools, photos, Adobe data, XMPs, generated renders, cubes and fit files outside git. The private workspace is `C:\Users\marco\oscuru-calibration`. Only Oscuru's fitted formulas, coefficients and synthetic tests go into the app repository.

- `out/fit/params.json` collects fits built by `model.build()` in `tools/lightroom/fit`. `tools/lightroom/swift/gen_params16.py` also reads `out/fit/sharpening.json`. Use `gen_tests16.py` for the fitted tests. Pass the destination Swift file to each generator. Keep existing table changes when updating the integration branch.
- The Lightroom plug-in loads when Lightroom opens. The original 8275-job queue is restored. The completed 592-job batch is in `queue/jobs.pr16.json`. The new measurements are in `tools/validate/work`, including `jobs_v2.json`, `jobs_pr16_holdout.json`, `pr16-grid.json`, and the two `validation_pr16_*.csv` files. Single-slider XMPs are under `work/xmp`, mattes under `work/mattes`.
- The original `build_sh2.sh` overlays another checkout's parameters and patches the old shaders. Build the unmodified integration commit instead. In Ubuntu WSL, from the Oscuru checkout, use a fresh directory for each build.

```sh
export PATH=/opt/swift/usr/bin:$PATH
tools=/mnt/c/Users/marco/oscuru-calibration/tools/validate
run=$(mktemp -d)
mkdir "$run/ref"
git archive HEAD ios/Packages/OscuruKit | tar -x -C "$run/ref"
cp -r "$tools/Package.swift" "$tools/Sources" "$run/"
cd "$run"
swift build -c release
python3 "$tools/run16.py" grain original holdout
```

The render command writes under `work/renders_pr16_final_*`. Archive prior results before rerunning. The scoring script resumes existing CSVs, so move the two old CSVs aside for a new comparison. From the calibration root in PowerShell, run

```powershell
$env:PYTHONPATH="tools/validate/pr16-packages;tools/validate;tools/lightroom/fit"
$env:OPENBLAS_NUM_THREADS="1"
python tools/validate/score16.py original holdout
python tools/validate/grain16.py
```

Noise reduction uses the separate harness under `raw-tools/nr-fit/local-harness-2026-12-12/` in the project files. The eolo smoothness run used `tools/nr/Smoothness16.swift` and wrote `out/fit/nr/pr16/noise-fit.txt`. Rebuild the fit binary for each revision. The dark-room comparisons and harness are in WSL under `~/pr16-check` (`preview.log`, `preview2.log`, `nr/Tests/OscuruCoreTests/Preview16.swift`).

## Tests

- On Linux install Mesa's Vulkan drivers and run `scripts/fetch-webgpu.sh`. From `ios/Packages/OscuruKit` run `swift test`, then `swift test -c release -Xswiftc -enable-testing --filter "OscuruGPUTests|OscuruRawTests"`.
- Regenerate the API with `UPDATE_API_DOCS=1 swift test` after changing PhotoAPI. Run `python3 scripts/check-strings.py` from the repository root.
- The Verify workflow also covers Metal, the engine and scripting, the unsigned iOS release build, UI tests in both languages and the CI Mac speed comparison.
