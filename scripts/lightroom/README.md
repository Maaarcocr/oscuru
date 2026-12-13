# Measuring Lightroom response

Use paired exports to distinguish a shared rendering error from a change caused by
a control. The unit of observation is the same pixel or region of the same RAW.
Keep the originals, Lightroom catalog, measurements and renders private.

## Run a comparison

Use Python 3.10 or later and NumPy. The functions in `experiment.py` take arrays
from a calibration runner. They do not operate Lightroom or change the editor.

1. Choose calibration scenes, development checks and an untouched test set before fitting.
   Split by scene and capture sequence. Multiple frames of one scene belong together.
   Record the file digests, app commit, renderer backend, Lightroom version, process
   version, lens and colour profile, as-shot white balance and export format.
2. Run `treatments(target)` for each input. A zero value disables the ten tested
   adjustments. Camera conversion, demosaicing, baseline exposure, the camera
   profile and the base tone curve can all still be active. Fix the remaining
   controls, including clarity, lens corrections and sharpening radius, across
   the run. Check the effective settings Lightroom returns with `check_settings`.
3. Render each row in both engines at the same native dimensions and orientation.
   Check the output profiles and alignment first. A mismatch invalidates that
   pair. Repeat a reference export and compare decoded samples to measure
   repeatability. Avoid JPEG, resizing and output sharpening.
4. For colour, decode 16-bit ProPhoto TIFFs with the transfer function of the
   actual embedded profile. Average both outputs over the same 8 × 8 cells
   in linear ProPhoto, then convert to Lab D50. For detail, subtract each
   cell's Lab value from corresponding native pixel samples. Use the same
   sample coordinates across treatments and engines, covering every Bayer phase.
5. For each group, run `effects` on those paired vectors. Score final images
   separately with CIEDE2000 and direct sRGB exports. Report mean absolute
   error, tails and exact RGB counts, with and without black. A clipped black
   pixel can match exactly despite a loss of detail.

```python
from experiment import blocks, check_settings, effects, treatments

target = dict(ColorNoiseReduction=25, LuminanceSmoothing=20, Sharpness=50,
              Exposure2012=1.25, Highlights2012=-68, Shadows2012=35,
              Whites2012=-8, Blacks2012=-10, Texture=10, Vibrance=15)
rows = list(treatments(target))  # Set luminance and sharpening per capture.
# After exporting, keep effective_settings, oscuru and lightroom in row order.
check_settings(effective_settings, target)
for group, indices in blocks():
    toggles, terms = effects(group, oscuru[indices], lightroom[indices])
```

## Interpretation

The default design uses 30 renders per engine per photo. It tests all eight
detail combinations, then all eight exposure, highlights and shadows combinations
with detail enabled, then all sixteen combinations of whites, blacks, texture
and vibrance with the earlier groups enabled. Neighbouring groups share their
endpoint. This yields 56 paired single-control changes per photo.

Each toggle measures the difference between the two engines’ **response vectors**.
A gain of 1 means the projection of Oscuru’s response onto Lightroom’s has the
same magnitude. Check error RMS as well. A perpendicular colour shift can have
gain 1. Gain is undefined when the reference response is zero.

The squared RMS of the constant term measures the bias shared across the tested
settings. Squared RMS of the remaining terms accounts for main effects and
interactions. They sum to the mean squared vector error within the group.
This identity uses Euclidean vectors. It does not apply to CIEDE2000.

A shared error does not identify a particular upstream stage. Use known input
patches, matched mosaic and linear DNGs, profile bypasses and signed exposure
sweeps to isolate it. The design measures two levels per control and only
within-group interactions. Change the groups or take intermediate samples to
test cross-group interactions and nonlinear response.

Keep the check set fixed while comparing candidates. Inspect per-scene and
per-control regressions, repeat on fresh holdouts and retain earlier results.
Once a held-out result informs tuning, use new scenes for the next blind test.

Run `python3 -m unittest discover -s scripts/lightroom` from the repository root.
