# Lightroom calibration renders

Tools for rendering a reference set in Lightroom Classic. The aim is to make Oscuru's settings behave like Camera Raw's, so that Lightroom presets import faithfully and the assistant's Lightroom instincts hold. The renders are ground truth for fitting the engine: each one changes one control from a baseline, plus some random combinations to check against.

Nothing here ships in the app.

## What it renders

| Set | On | What it measures |
| --- | --- | --- |
| Baseline and profiles | photos, chart | Adobe Color and the other Adobe Raw profiles at zero, and under exposure: the base rendering |
| Exposure, white balance, tone (`Contrast2012` … `Blacks2012`), `Texture`, `Clarity2012`, `Dehaze`, `Vibrance`, `Saturation` | 4 photos, chart | Each control on its own, at -100 … 100 |
| Point curves, parametric curve, HSL, colour grading, calibration, grayscale | 4 photos, chart, HALD | Each control on its own; on the HALD this is an exact 3D LUT of the control |
| Vignette | 4 photos | Amount, midpoint, feather, roundness, style |
| Grain, sharpening, noise reduction | 3 photos, 1024 px crops at full size | Detail a downsized export would hide |
| Lightroom's own develop presets | 3 photos, HALD | Validating preset import end to end |
| Adobe's profiles with looks (creative profiles) | 3 photos, HALD | Validating our reading of their colour tables (DNG SDK) |
| Random combinations | every photo | Validating fitted models |

The chart is synthetic (`chart/`, `make-chart`): flat patches in the camera's own linear RGB, written over one of the test photos with Oscuru's own DNG code. That gives Lightroom and Oscuru the exact same input with the iPhone's colour matrices. `sources/chart.json` lists each patch's rectangle and camera RGB value.

Renders are 16-bit TIFFs, ZIP-compressed, in ProPhoto RGB, 1024 px on the long edge. HALD renders are full size in sRGB, and detail crops are full size. A full run is about 3,000 renders with the 14 photos, plus one set per preset and look Lightroom has.

## The pieces

- `OscuruRenders.lrplugin`: the Lightroom Classic plugin. It loads by itself from `~/Library/Application Support/Adobe/Lightroom/Modules`. On start it writes `out/alive.json` and `out/presets.json` (every develop preset with its settings). Then it watches `queue/`. When `queue/go` appears, it renders `queue/jobs.json` into `out/renders/<id>.tif`. For each job it appends a line to `out/manifest.jsonl`, including the settings Lightroom ended up with. Jobs that already have a render are skipped, so a run can be restarted. Jobs with a preset or a look get a fresh copy of the photo, so nothing they leave on it (masks, looks) leaks into other jobs.
- `fetch-photos.sh` downloads the test photos.
- `jobs.py` writes the job list. `--smoke` writes a short list with one job of every kind.
- `profiles.py` finds Adobe's look profiles (`out/looks.json`) and copies them to `out/adobe-xmp/`. Those files are Adobe's data and never go into git.
- `hald.py` makes the identity HALD and turns rendered HALDs into `.cube` files.
- `check.py` reports:
  - what rendered and what failed;
  - every setting Lightroom did not keep under the name we used;
  - looks that did not take;
  - renders identical to their baseline;
  - whether the HALD baseline is the identity;
  - the colour profile embedded in the files.
- `run.sh` puts it together on the Mac: `setup`, `start`, `smoke`, `full`, `cubes`, `status`.
- `test/`: `python3 -I tools/lightroom/test/test_tools.py` tests the Python tools. It also tests the plugin against a pretend Lightroom when `lua5.1` is installed.

## On the day

Before the trial, turn on Remote Control in the Claude desktop app, with this repository's folder.

The test photos are downloaded by `fetch-photos.sh` (which `run.sh setup` calls): 14 raw files from raw.pixls.us (CC0) and PIXLS.US Play Raw (mostly CC BY-SA). There are 11 iPhones (iPhone 6s to 17 Pro Max, one ProRAW) and 3 other cameras for faces. They cover a ColorChecker, skin, foliage, night, strong colour, sky and high contrast. `photos/SOURCES.md` lists each file's source and licence. They are for calibration only, never for git or the app. The first four by name get every sweep. Photos of your own can be added to the folder too.

Then:
1. Start the Lightroom plan's 7-day trial, install Lightroom Classic, open it once and sign in.
2. `tools/lightroom/run.sh setup`, then `run.sh start`.
3. `run.sh smoke`. Read `check.py`'s report before going on:
   - `settingsNotTaken` must be empty. A setting listed there has another name in Lightroom's SDK. Fix it in `jobs.py`, then rerun the smoke run.
   - `looksTaken` must be all true. If looks don't take through `Look = {Name, UUID, Amount}`, drop the look jobs and validate profiles through presets instead.
   - `unchanged` must be empty, and `baselineRepeatDifference` must be 0.
   - `haldBaselineWorstError` should be about 0.
   - `colourSpaces` should say ProPhoto for photos and sRGB for the HALD. If it doesn't, the export ignored the colour space: note what it used, and convert later.
4. `run.sh full`, then `run.sh cubes`.
5. Keep `~/oscuru-calibration/out`, then cancel the trial before day 7.
