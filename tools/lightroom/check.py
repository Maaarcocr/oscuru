"""Checks a run: what rendered, whether Lightroom took each setting under the name we gave it,
whether renders differ from their baseline, whether the HALD baseline is the identity, and which
colour space the files are in.

    python3 -I check.py <root> [--pixels N]

--pixels N compares N renders (at random, seeded) against their baseline; with --smoke-sized runs
use a large N to compare them all. Prints a report and writes out/check.json.
"""
import json
import os
import random
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tiff16  # noqa: E402


def same(a, b):
    if isinstance(a, (int, float)) and not isinstance(a, bool) and isinstance(b, (int, float)) and not isinstance(b, bool):
        return abs(a - b) <= 0.011 * max(1, abs(a))
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return a == b


def icc_description(path):
    """The colour profile's description embedded in a TIFF, or None."""
    with open(path, "rb") as f:
        b = f.read()
    end = "<" if b[:2] == b"II" else ">"
    ifd = struct.unpack_from(end + "I", b, 4)[0]
    for i in range(struct.unpack_from(end + "H", b, ifd)[0]):
        e = ifd + 2 + i * 12
        tag, _, count, offset = struct.unpack_from(end + "HHII", b, e)
        if tag != 34675:
            continue
        icc = b[offset:offset + count]
        tags = struct.unpack_from(">I", icc, 128)[0]
        for t in range(tags):
            sig, at, size = struct.unpack_from(">4sII", icc, 132 + t * 12)
            if sig != b"desc":
                continue
            kind = icc[at:at + 4]
            if kind == b"desc":
                n = struct.unpack_from(">I", icc, at + 8)[0]
                return icc[at + 12:at + 12 + n].rstrip(b"\0").decode("latin-1")
            if kind == b"mluc":
                length, start = struct.unpack_from(">II", icc, at + 20)
                return icc[at + start:at + start + length].decode("utf-16-be")
    return None


def mean_difference(a, b):
    wa, ha, va = tiff16.read(a)
    wb, hb, vb = tiff16.read(b)
    if (wa, ha) != (wb, hb):
        return None
    step = max(1, len(va) // 300000)
    total = sum(abs(va[i] - vb[i]) for i in range(0, len(va), step))
    return total / (len(range(0, len(va), step)) * 65535)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    root = os.path.expanduser(sys.argv[1])
    pixels = int(sys.argv[sys.argv.index("--pixels") + 1]) if "--pixels" in sys.argv else 40
    with open(os.path.join(root, "queue", "jobs.json")) as f:
        queue = json.load(f)
    jobs = {j["id"]: j for j in queue["jobs"]}
    lines = {}
    manifest = os.path.join(root, "out", "manifest.jsonl")
    if os.path.exists(manifest):
        with open(manifest) as f:
            for line in f:
                if line.strip():
                    entry = json.loads(line)
                    lines[entry["id"]] = entry
    renders = os.path.join(root, "out", "renders")
    report = {"jobs": len(jobs)}
    rendered = [i for i in jobs if os.path.exists(os.path.join(renders, i + ".tif"))]
    failed = {i: e.get("error") for i, e in lines.items() if not e.get("ok") and i not in rendered}
    report["rendered"] = len(rendered)
    report["failed"] = len(failed)
    report["missing"] = len(jobs) - len(rendered) - len(failed)
    report["failures"] = dict(list(failed.items())[:20])

    # Did Lightroom keep each setting as we named it?
    ignored = {}
    for i in rendered:
        entry = lines.get(i)
        if not entry or "settings" not in entry:
            continue
        got = entry["settings"] or {}
        asked = jobs[i]["settings"]
        for name, value in asked.items():
            # The plugin sends temperature and tint without WhiteBalance (see Runner.lua).
            if name == "WhiteBalance" and ("Temperature" in asked or "Tint" in asked):
                continue
            if not same(value, got.get(name)):
                ignored.setdefault(name, []).append({"job": i, "asked": value, "got": got.get(name)})
    report["settingsNotTaken"] = {k: v[:3] for k, v in ignored.items()}
    looks = [i for i in rendered if jobs[i].get("look")]
    report["looksTaken"] = {i: (lines.get(i, {}).get("settings") or {}).get("Look") is not None for i in looks}

    # Renders against their baseline.
    def baseline_of(i):
        prefix = i.split("__")[0]
        b = prefix + "__crop-baseline" if (jobs[i].get("size") or {}).get("crop100") else prefix + "__baseline"
        return b if b in jobs and b != i else None

    rng = random.Random(1)
    candidates = [i for i in rendered if baseline_of(i) in rendered]
    sample = candidates if len(candidates) <= pixels else rng.sample(candidates, pixels)
    differences = {}
    for i in sample:
        d = mean_difference(os.path.join(renders, i + ".tif"), os.path.join(renders, baseline_of(i) + ".tif"))
        differences[i] = d
    report["unchanged"] = sorted(i for i, d in differences.items() if d is not None and d < 1e-4 and not i.endswith("baseline-again"))
    if "baseline-again" in " ".join(differences):
        report["baselineRepeatDifference"] = {i: d for i, d in differences.items() if i.endswith("baseline-again")}
    report["differences"] = {i: round(d, 5) if d is not None else None for i, d in sorted(differences.items())}

    # The HALD baseline should be the identity.
    hald = os.path.join(renders, "hald__baseline.tif")
    if os.path.exists(hald):
        width, _, values = tiff16.read(hald)
        level = round(width ** (1 / 3))
        cube = level * level
        worst = 0
        for index in range(0, width * width, 7):
            want = (index % cube, (index // cube) % cube, index // (cube * cube))
            for c in range(3):
                worst = max(worst, abs(values[index * 3 + c] - round(want[c] * 65535 / (cube - 1))))
        report["haldBaselineWorstError"] = worst / 65535

    spaces = {}
    for i in rendered[:: max(1, len(rendered) // 50)]:
        d = icc_description(os.path.join(renders, i + ".tif"))
        spaces.setdefault(str(d), 0)
        spaces[str(d)] += 1
    report["colourSpaces"] = spaces

    with open(os.path.join(root, "out", "check.json"), "w") as f:
        json.dump(report, f, indent=1)
    print(json.dumps({k: v for k, v in report.items() if k != "differences"}, indent=1))


if __name__ == "__main__":
    main()
