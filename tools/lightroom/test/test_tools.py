"""Tests for the Python side, without Lightroom: TIFF reading (as Lightroom writes it), HALD
round trips, the job list and the checker on a pretend run.

    python3 -I tools/lightroom/test/test_tools.py
"""
import array
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)
sys.path.insert(0, TOOLS)
sys.path.insert(0, HERE)
import fake_dng  # noqa: E402
import hald  # noqa: E402
import make_chart  # noqa: E402
import tiff16  # noqa: E402


def write_deflate_tiles(path, width, height, rgb, tile=16, big_endian=False):
    """A 16-bit RGB TIFF in Deflate-compressed tiles with the horizontal predictor."""
    end = ">" if big_endian else "<"
    across, down = (width + tile - 1) // tile, (height + tile - 1) // tile
    tiles = []
    for t in range(across * down):
        x0, y0 = (t % across) * tile, (t // across) * tile
        values = []
        for y in range(tile):
            row = []
            for x in range(tile):
                sx, sy = min(width - 1, x0 + x), min(height - 1, y0 + y)
                row += rgb[(sy * width + sx) * 3:(sy * width + sx) * 3 + 3]
            diffs = row[:3] + [(row[i] - row[i - 3]) & 0xFFFF for i in range(3, len(row))]
            values += diffs
        tiles.append(zlib.compress(struct.pack(end + "%dH" % len(values), *values)))
    entries = [(256, 4, [width]), (257, 4, [height]), (258, 3, [16, 16, 16]), (259, 3, [8]), (262, 3, [2]), (277, 3, [3]),
               (317, 3, [2]), (322, 4, [tile]), (323, 4, [tile]), (324, 4, None), (325, 4, [len(t) for t in tiles])]
    out = bytearray((b"MM" if big_endian else b"II") + struct.pack(end + "HI", 42, 8))
    values_at = 8 + 2 + len(entries) * 12 + 4
    blobs = bytearray()
    data_at = values_at + 6 + 8 * len(tiles)
    offsets, at = [], data_at
    for t in tiles:
        offsets.append(at)
        at += len(t)
    out += struct.pack(end + "H", len(entries))
    for tag, typ, vals in entries:
        if vals is None:
            vals = offsets
        size = (2 if typ == 3 else 4) * len(vals)
        if size <= 4:
            field = struct.pack(end + ("%dH" % len(vals) if typ == 3 else "I"), *vals).ljust(4, b"\0")
        else:
            field = struct.pack(end + "I", values_at + len(blobs))
            blobs += struct.pack(end + ("%dH" if typ == 3 else "%dI") % len(vals), *vals)
        out += struct.pack(end + "HHI", tag, typ, len(vals)) + field
    out += struct.pack(end + "I", 0)
    out += blobs
    assert len(out) == data_at, (len(out), data_at)
    for t in tiles:
        out += t
    with open(path, "wb") as f:
        f.write(out)


class Tools(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.dir)

    def test_tiff_round_trips(self):
        width, height = 37, 21
        rgb = [(i * 977) % 65536 for i in range(width * height * 3)]
        plain = os.path.join(self.dir, "plain.tif")
        tiff16.write(plain, width, height, rgb)
        self.assertEqual(tiff16.read(plain), (width, height, array.array("H", rgb)))
        for big in (False, True):
            packed = os.path.join(self.dir, "packed.tif")
            write_deflate_tiles(packed, width, height, rgb, big_endian=big)
            self.assertEqual(tiff16.read(packed), (width, height, array.array("H", rgb)))

    def test_hald_identity_becomes_identity_cube(self):
        image = os.path.join(self.dir, "hald.tif")
        cube = os.path.join(self.dir, "id.cube")
        hald.make(image, 4)
        hald.to_cube(image, cube)
        with open(cube) as f:
            lines = f.read().split("\n")
        self.assertIn("LUT_3D_SIZE 16", lines)
        rows = [l for l in lines if l and l[0].isdigit()]
        self.assertEqual(len(rows), 16 ** 3)
        self.assertEqual(rows[1], "%.6f 0.000000 0.000000" % (1 / 15))
        self.assertEqual(rows[16], "0.000000 %.6f 0.000000" % (1 / 15))
        self.assertEqual(rows[-1], "1.000000 1.000000 1.000000")

    def test_jobs_and_check_on_a_pretend_run(self):
        root = os.path.join(self.dir, "root")
        for d in ("photos", "sources", "out/renders"):
            os.makedirs(os.path.join(root, d))
        for n in range(5):
            fake_dng.make(os.path.join(root, "photos", "IMG_%d.dng" % n))
        hald.make(os.path.join(root, "sources", "hald8.tif"), 4)
        with open(os.path.join(root, "out", "presets.json"), "w") as f:
            json.dump([{"folder": "Color", "name": "Warm", "uuid": "P1", "settings": {}}], f)
        with open(os.path.join(root, "out", "looks.json"), "w") as f:
            json.dump([{"name": "Vintage 01", "uuid": "L1", "group": "Vintage"}], f)
        run = lambda *a: subprocess.run([sys.executable, "-I"] + list(a), check=True, capture_output=True, text=True).stdout
        self.assertIn("jobs (full)", run(os.path.join(TOOLS, "jobs.py"), root))
        with open(os.path.join(root, "queue", "jobs.json")) as f:
            full = json.load(f)["jobs"]
        self.assertTrue(any(j["id"] == "IMG-0__look-Vintage-01" for j in full))
        self.assertFalse(any(j["id"].startswith("hald__look") for j in full))
        self.assertTrue(all(j.get("base") == "rendered" for j in full if j["id"].startswith("hald__")))
        run(os.path.join(TOOLS, "jobs.py"), root, "--smoke")
        with open(os.path.join(root, "queue", "jobs.json")) as f:
            jobs = json.load(f)["jobs"]
        # Pretend Lightroom ran: every job renders the HALD, the "changed" ones a little darker;
        # one setting comes back under another value, and one job fails.
        manifest = []
        width, height, values = tiff16.read(os.path.join(root, "sources", "hald8.tif"))
        for j in jobs:
            if j["id"].endswith("temperature-3000"):
                manifest.append({"id": j["id"], "ok": False, "error": "boom"})
                continue
            darker = "baseline" not in j["id"]
            tiff16.write(os.path.join(root, "out", "renders", j["id"] + ".tif"), width, height, [v // 2 if darker else v for v in values])
            settings = dict(j["settings"])
            if "Highlights2012" in settings:
                settings["Highlights2012"] = 0
            manifest.append({"id": j["id"], "ok": True, "settings": settings})
        with open(os.path.join(root, "out", "manifest.jsonl"), "w") as f:
            f.write("\n".join(json.dumps(m) for m in manifest) + "\n")
        report = json.loads(run(os.path.join(TOOLS, "check.py"), root, "--pixels", "100"))
        self.assertEqual(report["failed"], 1)
        self.assertEqual(report["missing"], 0)
        self.assertEqual(list(report["settingsNotTaken"]), ["Highlights2012"])
        self.assertEqual(report["unchanged"], [])
        self.assertEqual(report["haldBaselineWorstError"], 0)
        self.assertEqual(report["baselineRepeatDifference"]["IMG-0__baseline-again"], 0)


    def test_chart_keeps_the_camera_and_its_neutral(self):
        camera = os.path.join(self.dir, "camera.dng")
        fake_dng.make(camera)
        out = os.path.join(self.dir, "chart.dng")
        subprocess.run([sys.executable, "-I", os.path.join(TOOLS, "make_chart.py"), camera, out, os.path.join(self.dir, "chart.json")], check=True, capture_output=True)
        with open(out, "rb") as f:
            data = f.read()
        tags = make_chart.read_tags(data)
        self.assertEqual(tags[262][2], [34892])
        self.assertEqual(tags[50708][2].rstrip(b"\0"), b"Test camera")
        self.assertEqual(tags[50728][2], [500, 1000, 1000, 1000, 700, 1000])
        with open(os.path.join(self.dir, "chart.json")) as f:
            chart = json.load(f)
        self.assertEqual(chart["neutral"], [0.5, 1.0, 0.7])
        # The brightest grey is the neutral at white, and the pixels say so.
        top = [p for p in chart["patches"] if p["name"] == "grey +0.00 EV"][0]
        width = tags[256][2][0]
        offset = tags[273][2][0] + ((top["y"] + 5) * width + top["x"] + 5) * 6
        self.assertEqual(list(struct.unpack_from("<3H", data, offset)), [32768, 65535, 45874])

    @unittest.skipUnless(shutil.which("lua5.1"), "needs lua5.1 (Lightroom's Lua)")
    def test_plugin_against_a_pretend_lightroom(self):
        home = os.path.join(self.dir, "home")
        root = os.path.join(home, "oscuru-calibration")
        for d in ("photos", "sources", "out"):
            os.makedirs(os.path.join(root, d))
        for n in range(4):
            fake_dng.make(os.path.join(root, "photos", "IMG_%d.dng" % n))
        hald.make(os.path.join(root, "sources", "hald8.tif"), 4)
        with open(os.path.join(root, "out", "presets.json"), "w") as f:
            json.dump([{"folder": "Color", "name": "Warm", "uuid": "P1", "settings": {}}], f)
        with open(os.path.join(root, "out", "looks.json"), "w") as f:
            json.dump([{"name": "Vintage 01", "uuid": "L1", "group": "Vintage"}], f)
        plugin = os.path.join(TOOLS, "OscuruRenders.lrplugin")
        env = dict(os.environ, HOME=home)
        for args in (["--smoke"], []):
            shutil.rmtree(os.path.join(root, "out", "renders"), ignore_errors=True)
            for name in ("manifest.jsonl", "finished", "status.json"):
                if os.path.exists(os.path.join(root, "out", name)):
                    os.remove(os.path.join(root, "out", name))
            subprocess.run([sys.executable, "-I", os.path.join(TOOLS, "jobs.py"), root] + args, check=True, capture_output=True)
            if not args:
                # Every kind of job, not all of them.
                path = os.path.join(root, "queue", "jobs.json")
                with open(path) as f:
                    queue = json.load(f)
                kinds = {}
                for j in queue["jobs"]:
                    kind = (j["id"].split("__")[0][:4], j["id"].split("__")[1].split("-")[0], bool(j.get("size")))
                    kinds.setdefault(kind, j)
                queue["jobs"] = list(kinds.values())
                with open(path, "w") as f:
                    json.dump(queue, f)
            result = subprocess.run(["lua5.1", os.path.join(HERE, "mock_run.lua"), plugin, root], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("ok:", result.stdout)


if __name__ == "__main__":
    unittest.main()
