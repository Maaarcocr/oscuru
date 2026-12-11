"""Writes queue/jobs.json: every render to ask Lightroom Classic for.

    python3 -I jobs.py <root> [--smoke]

<root> is ~/oscuru-calibration. It reads:
  photos/*              the test raw files (sorted by name; the first SWEEP_PHOTOS get every sweep;
                        run.py setup downloads a set)
  sources/chart.dng     the synthetic chart (make_chart.py), if there
  sources/hald8.tif     the identity HALD (hald.py make), if there
  out/presets.json      Lightroom's own develop presets, written by the plugin when it starts
  out/looks.json        Adobe's profiles with looks (profiles.py), if there

Settings use the names of Lightroom's develop settings (the same as the crs: names in XMP
presets). Each job is one change from the baseline, so each render isolates one control, except
the validation jobs, which combine several at random (seeded, so the list is the same every time).
"""
import glob
import json
import os
import random
import re
import sys

RAW_EXTENSIONS = {".dng", ".arw", ".nef", ".cr2", ".cr3", ".raf", ".orf", ".rw2"}
SWEEP_PHOTOS = 4
DETAIL_PHOTOS = 3
PRESET_PHOTOS = 3
VALIDATION_PER_PHOTO = 40

BASES = {
    # Raw files: Lightroom's default profile, the camera's white balance, and nothing that looks at
    # detail or the lens, so tone and colour are measured on their own.
    # Lightroom's default profile, Adobe Color, is a look on top of Adobe Standard, so it is left
    # as Lightroom sets it; the other Adobe Raw profiles are looks too (profile jobs below).
    "raw": {
        "WhiteBalance": "As Shot",
        "Sharpness": 0,
        "LuminanceSmoothing": 0,
        "ColorNoiseReduction": 0,
        "LensProfileEnable": 0,
        "AutoLateralCA": 0,
    },
    # Rendered files (the HALD): Lightroom's defaults for them, which should leave it unchanged.
    "rendered": {"Sharpness": 0, "LuminanceSmoothing": 0, "ColorNoiseReduction": 0},
}

STEPS = [-100, -75, -50, -25, -10, 10, 25, 50, 75, 100]
EXTREMES = [-100, -50, 50, 100]

# Global tone and presence controls.
TONE = ["Contrast2012", "Highlights2012", "Shadows2012", "Whites2012", "Blacks2012"]
PRESENCE = ["Texture", "Clarity2012", "Dehaze", "Vibrance", "Saturation"]
POINT_PRESENCE = ["Vibrance", "Saturation"]  # the ones a HALD can measure
COLOURS = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]
CALIBRATION = ["RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation", "ShadowTint"]
PROFILES = ["Adobe Standard", "Adobe Neutral", "Adobe Landscape", "Adobe Portrait", "Adobe Vivid", "Adobe Monochrome"]  # besides Adobe Color
CURVE_KEYS = {"rgb": "ToneCurvePV2012", "red": "ToneCurvePV2012Red", "green": "ToneCurvePV2012Green", "blue": "ToneCurvePV2012Blue"}


def fmt(value):
    return ("%+g" % value).replace("+", "p").replace("-", "m").replace(".", "_")


def key(name):
    return re.sub(r"[^A-Za-z0-9]+", "-", name).strip("-")


def curve(points):
    flat = []
    for x, y in points:
        flat += [x, y]
    return flat


def point_sweeps():
    """Settings that act on each pixel alone: measurable on the chart and the HALD too."""
    jobs = []
    for channel, setting in CURVE_KEYS.items():
        for x in (64, 128, 192):
            for dy in (-64, -32, 32, 64):
                y = max(0, min(255, x + dy))
                jobs.append(("curve-%s-%d-%s" % (channel, x, fmt(dy)), {setting: curve([(0, 0), (x, y), (255, 255)]), "ToneCurveName2012": "Custom"}))
        jobs.append(("curve-%s-lift-blacks" % channel, {setting: curve([(0, 40), (255, 255)]), "ToneCurveName2012": "Custom"}))
        jobs.append(("curve-%s-drop-whites" % channel, {setting: curve([(0, 0), (255, 215)]), "ToneCurveName2012": "Custom"}))
    for name in ["ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights"]:
        for v in EXTREMES:
            jobs.append(("param-%s-%s" % (name[10:].lower(), fmt(v)), {name: v}))
    for name, values in [("ParametricShadowSplit", (10, 40)), ("ParametricMidtoneSplit", (30, 70)), ("ParametricHighlightSplit", (60, 90))]:
        for v in values:
            jobs.append(("param-%s-%d" % (name[10:].lower(), v), {name: v, "ParametricDarks": 50, "ParametricLights": 50}))
    for colour in COLOURS:
        for kind in ("Hue", "Saturation", "Luminance"):
            for v in EXTREMES:
                jobs.append(("hsl-%s-%s-%s" % (colour.lower(), kind.lower(), fmt(v)), {"%sAdjustment%s" % (kind, colour): v}))
    ranges = [("shadow", "SplitToningShadowHue", "SplitToningShadowSaturation", "ColorGradeShadowLum"),
              ("midtone", "ColorGradeMidtoneHue", "ColorGradeMidtoneSat", "ColorGradeMidtoneLum"),
              ("highlight", "SplitToningHighlightHue", "SplitToningHighlightSaturation", "ColorGradeHighlightLum"),
              ("global", "ColorGradeGlobalHue", "ColorGradeGlobalSat", "ColorGradeGlobalLum")]
    for name, hue, sat, lum in ranges:
        for h in (0, 60, 120, 180, 240, 300):
            jobs.append(("grade-%s-hue%d" % (name, h), {hue: h, sat: 50}))
        for s in (10, 25, 50, 100):
            jobs.append(("grade-%s-sat%d" % (name, s), {hue: 30, sat: s}))
        for v in EXTREMES:
            jobs.append(("grade-%s-lum%s" % (name, fmt(v)), {lum: v}))
    split = {"SplitToningShadowHue": 220, "SplitToningShadowSaturation": 50, "SplitToningHighlightHue": 40, "SplitToningHighlightSaturation": 50}
    for v in (0, 25, 75, 100):
        jobs.append(("grade-blending%d" % v, dict(split, ColorGradeBlending=v)))
    for v in EXTREMES:
        jobs.append(("grade-balance%s" % fmt(v), dict(split, SplitToningBalance=v)))
    for name in CALIBRATION:
        for v in EXTREMES:
            jobs.append(("calibration-%s-%s" % (name.lower(), fmt(v)), {name: v}))
    for name in POINT_PRESENCE:
        for v in STEPS:
            jobs.append(("%s-%s" % (name.lower(), fmt(v)), {name: v}))
    jobs.append(("grayscale", {"ConvertToGrayscale": True}))
    return jobs


def raw_sweeps():
    """Settings for raw files only: exposure, white balance, the adaptive tone controls, profiles."""
    jobs = [("baseline", {})]
    for v in (-3, -2, -1, -0.5, 0.5, 1, 2, 3):
        jobs.append(("exposure-%s" % fmt(v), {"Exposure2012": v}))
    for name in TONE + [p for p in PRESENCE if p not in POINT_PRESENCE]:
        for v in STEPS:
            jobs.append(("%s-%s" % (name.lower(), fmt(v)), {name: v}))
    for t in (2500, 3500, 4500, 5500, 6500, 7500, 9000, 12000):
        jobs.append(("temperature-%d" % t, {"WhiteBalance": "Custom", "Temperature": t}))
    for t in (-100, -50, -20, 20, 50, 100):
        jobs.append(("tint-%s" % fmt(t), {"WhiteBalance": "Custom", "Tint": t}))
    return jobs


def look_base(full):
    """Settings a look needs beside it. A monochrome look only renders grey with the photo's
    ConvertToGrayscale on, which Lightroom sets itself when you pick a B&W profile."""
    params = (full or {}).get("Parameters") or {} if isinstance(full, dict) else {}
    return {"ConvertToGrayscale": True} if params.get("ConvertToGrayscale") is True else {}


def profile_jobs(looks):
    """Adobe's raw profiles. Adobe Color and its siblings are looks over Adobe Standard; Adobe
    Standard itself is the camera profile with no look. Each also under exposure, for its curve."""
    by_name = {l["name"]: l for l in looks}
    jobs = []
    for profile in ["Adobe Color"] + PROFILES:
        label = "profile-%s" % key(profile).lower()
        if profile == "Adobe Standard":
            extra = {"clearLook": True}
            settings = {"CameraProfile": "Adobe Standard"}
        elif profile in by_name:
            full = by_name[profile].get("look")
            if isinstance(full, dict) and full.get("Parameters"):
                extra = {"look": dict(full, Name=profile, UUID=by_name[profile]["uuid"], Amount=1.0)}
            else:
                extra = {"look": {"Name": profile, "UUID": by_name[profile]["uuid"], "Amount": 1.0}}
            settings = look_base(full)
        else:
            continue
        jobs.append((label, settings, extra))
        if profile in ("Adobe Color", "Adobe Standard"):
            for v in (-2, 2):
                jobs.append(("%s-exposure-%s" % (label, fmt(v)), dict(settings, Exposure2012=v), extra))
    return jobs


def vignette_sweeps():
    jobs = []
    for v in EXTREMES:
        jobs.append(("vignette-%s" % fmt(v), {"PostCropVignetteAmount": v}))
    for name, values in [("Midpoint", (0, 25, 75, 100)), ("Feather", (0, 100)), ("Roundness", (-100, 100)), ("HighlightContrast", (50, 100))]:
        for v in values:
            jobs.append(("vignette-%s-%s" % (name.lower(), fmt(v)), {"PostCropVignetteAmount": -50, "PostCropVignette" + name: v}))
    for style in (1, 2, 3):
        jobs.append(("vignette-style%d" % style, {"PostCropVignetteAmount": -50, "PostCropVignetteStyle": style}))
    return jobs


def detail_sweeps():
    """Full-size crops: grain, sharpening and noise reduction."""
    jobs = [("crop-baseline", {})]
    for v in (25, 50, 100):
        jobs.append(("grain-amount%d" % v, {"GrainAmount": v}))
    for v in (0, 50, 100):
        jobs.append(("grain-size%d" % v, {"GrainAmount": 50, "GrainSize": v}))
    for v in (0, 100):
        jobs.append(("grain-frequency%d" % v, {"GrainAmount": 50, "GrainFrequency": v}))
    for v in (40, 80, 150):
        jobs.append(("sharpness%d" % v, {"Sharpness": v}))
    for name, values in [("SharpenRadius", (0.5, 3)), ("SharpenDetail", (0, 100)), ("SharpenEdgeMasking", (50, 100))]:
        for v in values:
            jobs.append(("%s%s" % (name.lower(), fmt(v)), {"Sharpness": 80, name: v}))
    for v in (25, 50, 100):
        jobs.append(("luminance-nr%d" % v, {"LuminanceSmoothing": v}))
    for v in (25, 50, 100):
        jobs.append(("colour-nr%d" % v, {"ColorNoiseReduction": v}))
    return jobs


def validation(rng, count):
    """Several controls at once, at random: what fitted models are checked against."""
    pool = [(name, -100, 100) for name in TONE + PRESENCE] + [("Exposure2012", -2, 2)]
    pool += [("HueAdjustment%s" % c, -60, 60) for c in COLOURS] + [("SaturationAdjustment%s" % c, -60, 60) for c in COLOURS]
    pool += [("LuminanceAdjustment%s" % c, -60, 60) for c in COLOURS] + [(name, -60, 60) for name in CALIBRATION]
    jobs = []
    for index in range(count):
        settings = {}
        for name, low, high in rng.sample(pool, rng.randint(3, 7)):
            settings[name] = round(rng.uniform(low, high), 2 if name == "Exposure2012" else 0)
        if rng.random() < 0.5:
            settings.update({"SplitToningShadowHue": rng.randint(0, 359), "SplitToningShadowSaturation": rng.randint(5, 40),
                             "SplitToningHighlightHue": rng.randint(0, 359), "SplitToningHighlightSaturation": rng.randint(5, 40)})
        if rng.random() < 0.5:
            x = rng.randint(40, 215)
            settings.update({"ToneCurvePV2012": curve([(0, rng.randint(0, 30)), (x, max(0, min(255, x + rng.randint(-30, 30)))), (255, rng.randint(225, 255))]),
                             "ToneCurveName2012": "Custom"})
        jobs.append(("validate-%02d" % index, settings))
    return jobs


def uses_ai(preset):
    """Presets with masks (the Adaptive ones: subject, sky, people) make Lightroom compute AI masks,
    which asks in dialogs that stop an unattended run, and they are local adjustments a Style does
    not carry yet. Left out until masks are in scope."""
    text = json.dumps(preset.get("settings") or {})
    return preset.get("folder", "").lower().startswith("adaptive") or "Mask" in text or "Corrections" in text


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    root = os.path.expanduser(sys.argv[1])
    smoke = "--smoke" in sys.argv
    photos = sorted(p for p in glob.glob(os.path.join(root, "photos", "*")) if os.path.splitext(p)[1].lower() in RAW_EXTENSIONS)
    if not photos:
        sys.exit("no photos in %s/photos" % root)
    names = {}
    for p in photos:
        stem = key(os.path.splitext(os.path.basename(p))[0])
        names[p] = stem if stem not in names.values() else "%s-%d" % (stem, len(names))
    chart = os.path.join(root, "sources", "chart.dng")
    hald = os.path.join(root, "sources", "hald8.tif")
    presets = [p for p in load(os.path.join(root, "out", "presets.json"), []) if not uses_ai(p)]
    # Adaptive profiles are computed by AI per photo; they failed or did nothing in the smoke run.
    # Camera-matching profiles (Profiles/Camera/<maker>/<model>) belong to one camera each, and
    # share names across models; they are left out.
    looks = [l for l in load(os.path.join(root, "out", "looks.json"), [])
             if "adaptive" not in (l.get("group", "") + l.get("name", "")).lower()
             and not re.search(r"[\\/]Profiles[\\/]Camera[\\/]", l.get("file", ""))]
    look_names = [l["name"] for l in looks]
    jobs = []

    def add(source, label, settings, **extra):
        rel = os.path.relpath(source, root)
        prefix = "chart" if source == chart else "hald" if source == hald else names[source]
        job = {"id": "%s__%s" % (prefix, label), "source": rel, "settings": settings}
        if source == hald:
            job["base"] = "rendered"
            job["colorSpace"] = "sRGB"
            job["size"] = {"full": True}
        job.update(extra)
        jobs.append(job)

    def look_settings(look):
        # The whole look from the profile's XMP when profiles.py could read it: Lightroom ignored
        # looks given by name and UUID alone, unless it had already seen them in full.
        full = look.get("look")
        if isinstance(full, dict) and full.get("Parameters"):
            return dict(full, Name=look["name"], UUID=look["uuid"], Amount=1.0)
        return {"Name": look["name"], "UUID": look["uuid"], "Amount": 1.0}

    # On a raw file, ConvertToGrayscale alone renders in colour under the default Adobe Color
    # look, whose own ConvertToGrayscale is false. Lightroom's B&W button also swaps in Adobe
    # Monochrome, so the grayscale job does the same. Rendered files (the HALD) have no look.
    mono = next((l for l in looks if l["name"] == "Adobe Monochrome"), None)

    def raw_extra(label):
        if label == "grayscale" and mono:
            return {"look": look_settings(mono)}
        return {}

    # For the smoke run, a look a preset already uses, if any: the shape Lightroom itself gives.
    preset_look = next((p for p in presets if isinstance((p.get("settings") or {}).get("Look"), dict)), None)

    if smoke:
        p = photos[0]
        add(p, "baseline", {})
        add(p, "exposure-p1", {"Exposure2012": 1})
        add(p, "highlights2012-m100", {"Highlights2012": -100})
        add(p, "hsl-red-hue-p100", {"HueAdjustmentRed": 100})
        add(p, "curve-rgb-128-p64", {"ToneCurvePV2012": curve([(0, 0), (128, 192), (255, 255)]), "ToneCurveName2012": "Custom"})
        add(p, "temperature-3000", {"WhiteBalance": "Custom", "Temperature": 3000})
        add(p, "tint-p50", {"WhiteBalance": "Custom", "Tint": 50})
        for label, settings, extra in profile_jobs(looks):
            if label in ("profile-adobe-standard", "profile-adobe-landscape"):
                add(p, label, settings, **extra)
        add(p, "grain-amount100", {"GrainAmount": 100}, size={"crop100": {"cx": 0.5, "cy": 0.5, "px": 1024}})
        if presets:
            add(p, "preset-" + key(presets[0]["name"]), {}, preset=presets[0]["uuid"])
        if looks:
            add(p, "look-" + key(looks[0]["name"]), {}, look=look_settings(looks[0]))
            if os.path.exists(chart):
                add(chart, "look-" + key(looks[0]["name"]), {}, look=look_settings(looks[0]))
        if preset_look:
            add(p, "look-from-preset-" + key(preset_look["name"]), {}, look=preset_look["settings"]["Look"])
        add(p, "baseline-again", {})
        if os.path.exists(chart):
            add(chart, "baseline", {})
            add(chart, "exposure-p1", {"Exposure2012": 1})
        if os.path.exists(hald):
            add(hald, "baseline", {})
            add(hald, "hsl-red-hue-p100", {"HueAdjustmentRed": 100})
            if preset_look:
                add(hald, "preset-with-look-" + key(preset_look["name"]), {}, preset=preset_look["uuid"])
    else:
        sweep = photos[:SWEEP_PHOTOS]
        for p in sweep:
            for label, settings in raw_sweeps() + point_sweeps() + vignette_sweeps():
                add(p, label, settings, **raw_extra(label))
            for label, settings, extra in profile_jobs(looks):
                add(p, label, settings, **extra)
        for p in photos[:DETAIL_PHOTOS]:
            for label, settings in detail_sweeps():
                add(p, label, settings, size={"crop100": {"cx": 0.5, "cy": 0.5, "px": 1024}})
        if os.path.exists(chart):
            for label, settings in raw_sweeps() + point_sweeps():
                add(chart, label, settings, **raw_extra(label))
            for label, settings, extra in profile_jobs(looks):
                add(chart, label, settings, **extra)
        if os.path.exists(hald):
            add(hald, "baseline", {})
            for label, settings in point_sweeps():
                add(hald, label, settings)
        rng = random.Random(20261210)
        for p in photos:
            for label, settings in validation(rng, VALIDATION_PER_PHOTO):
                add(p, label, settings)
        for preset in presets:
            label = "preset-%s-%s" % (key(preset["folder"]), key(preset["name"]))
            for p in photos[:PRESET_PHOTOS]:
                add(p, label, {}, preset=preset["uuid"])
            if os.path.exists(hald):
                add(hald, label, {}, preset=preset["uuid"])
        # Looks on the chart, not the HALD: a rendered file stores a look but does not draw it.
        for look in looks:
            label = "look-%s" % key(look["name"])
            if look_names.count(look["name"]) > 1:
                label += "-" + key(look["uuid"])[:8]
            for p in photos[:PRESET_PHOTOS]:
                add(p, label, look_base(look.get("look")), look=look_settings(look))
            if os.path.exists(chart):
                add(chart, label, look_base(look.get("look")), look=look_settings(look))

    ids = [j["id"] for j in jobs]
    if len(ids) != len(set(ids)):
        dupes = sorted({i for i in ids if ids.count(i) > 1})
        sys.exit("duplicate job ids: %s" % dupes[:10])
    queue = {"bases": BASES, "colorSpace": "ProPhotoRGB", "size": {"longEdge": 1024}, "compression": "compressionMethod_ZIP", "jobs": jobs}
    os.makedirs(os.path.join(root, "queue"), exist_ok=True)
    with open(os.path.join(root, "queue", "jobs.json"), "w") as f:
        json.dump(queue, f, indent=1)
    print("%d jobs (%s)" % (len(jobs), "smoke" if smoke else "full"))


if __name__ == "__main__":
    main()
