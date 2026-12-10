"""Renders Oscuru's calibration set in Lightroom Classic, on Windows or a Mac. See README.md.

    python run.py setup    folders, the test photos, the plugin, the chart DNG, the HALD, Adobe's look profiles
    python run.py start    opens Lightroom Classic and waits for the plugin to say it is alive
    python run.py smoke    a few renders of every kind, then the checks
    python run.py full     everything, then the checks (restartable: done renders are kept)
    python run.py cubes    .cube files from every HALD render
    python run.py status   how far the current run is

The working folder is ~/oscuru-calibration, or OSCURU_CALIBRATION.
"""
import glob
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hald  # noqa: E402

ROOT = os.path.expanduser(os.environ.get("OSCURU_CALIBRATION", "~/oscuru-calibration"))
WINDOWS = sys.platform.startswith("win")
if WINDOWS:
    MODULES = os.path.join(os.environ["APPDATA"], "Adobe", "Lightroom", "Modules")
else:
    MODULES = os.path.expanduser("~/Library/Application Support/Adobe/Lightroom/Modules")

PIXLS = "https://discuss.pixls.us/uploads/short-url/"
RAWPIXLS = "https://raw.pixls.us/data/Apple/"
# The test photos. The order sets the role: 01–04 get every sweep, 01–03 also the detail crops and
# the presets, all of them the validation combinations; the chart is made from 01 (iPhone 17 Pro
# Max). raw.pixls.us files are CC0; PIXLS.US Play Raw files are Creative Commons as listed. They are
# for calibration only: never commit them or ship them.
PHOTOS = [
    ("01-foliage-flowers.dng", PIXLS + "6myzwfisNbIB4gad13v8VQEoVrD.DNG", "iPhone 17 Pro Max", "greens, white petals, shade", "CC BY-SA 4.0", "https://discuss.pixls.us/t/57830"),
    ("02-colorchecker.dng", RAWPIXLS + "iPhone%208/RAW_2018_11_07_14_43_14_820_noflash.dng", "iPhone 8", "ColorChecker, paint chips", "CC0", "https://raw.pixls.us"),
    ("03-portrait-golden-hour.arw", PIXLS + "3FNjEQYshbhxgSk8GmWDy0pwwW5.ARW", "Sony", "skin, backlight, sunset sky", "CC BY-SA 4.0", "https://discuss.pixls.us/t/54881"),
    ("04-night-tower.dng", PIXLS + "bDiHaPAMq5ZnNYvIkyOpQGZNaL9.DNG", "iPhone 11", "night, saturated purple and blue light", "CC BY-SA 4.0", "https://discuss.pixls.us/t/27551"),
    ("05-lake-sky-proraw.dng", RAWPIXLS + "iPhone%2012%20Pro/IMG_1361.DNG", "iPhone 12 Pro (ProRAW)", "sky, reflections, dry grass", "CC0", "https://raw.pixls.us"),
    ("06-backlit-city.dng", RAWPIXLS + "iPhone%206s%20Plus/IMG_0853.DNG", "iPhone 6s Plus", "high contrast, sun in frame", "CC0", "https://raw.pixls.us"),
    ("07-pride-crowd.dng", PIXLS + "1mbxPud7YjGw9crOSvnWouaHrYG.DNG", "unknown DNG", "skin, saturated orange, crowd", "CC BY-NC-SA 4.0", "https://discuss.pixls.us/t/46225"),
    ("08-band-stage.dng", PIXLS + "2qHfSVNkD2gMZz6j1SRrNfjViIH.DNG", "iPhone 13 Pro Max", "harsh daylight, people, signage", "CC BY-SA 4.0", "https://discuss.pixls.us/t/51031"),
    ("09-summer-portrait.arw", PIXLS + "d3JuA2OONxBY9ssM104GkbfZzmJ.ARW", "Sony a6000", "skin in open shade, pink shirt", "CC BY-SA 4.0", "https://discuss.pixls.us/t/14077"),
    ("10-aerial-greens.dng", RAWPIXLS + "iPhone%207%20Plus/IMG_0739.DNG", "iPhone 7 Plus", "landscape greens, haze, clouds", "CC0", "https://raw.pixls.us"),
    ("11-mountain-lake.dng", PIXLS + "bWCEyhSxcdEBtPfjo38mGaNWBKY.dng", "iPhone 12 Pro", "blue water, sky, rock", "CC BY-SA 4.0", "https://discuss.pixls.us/t/45186"),
    ("12-building-hedge.dng", RAWPIXLS + "iPhone%20XS/IMG_1105.dng", "iPhone XS", "overcast, glass, foliage", "CC0", "https://raw.pixls.us"),
    ("13-indoor-laptop.dng", RAWPIXLS + "iPhone%20SE/A4973FFB-9CBD-4ED8-805D-E30F4AE08A95.dng", "iPhone SE", "indoor light, off-white", "CC0", "https://raw.pixls.us"),
    ("14-autumn-river.dng", PIXLS + "v2OVyuk0SviFrrWX8CCFR22xVS7.DNG", "iPhone 13", "autumn trees, haze, flat light", "Play Raw (licence not stated)", "https://discuss.pixls.us/t/56143"),
]


def path(*parts):
    return os.path.join(ROOT, *parts)


def python(script, *args):
    subprocess.run([sys.executable, "-I", os.path.join(HERE, script)] + list(args), check=True)


def fetch_photos():
    os.makedirs(path("photos"), exist_ok=True)
    lines = ["# Test photos", "", "Calibration only: not for git or the app.", "", "| File | Camera | Covers | Licence | From |", "| --- | --- | --- | --- | --- |"]
    for name, url, camera, covers, licence, page in PHOTOS:
        target = path("photos", name)
        for attempt in range(4):
            if os.path.exists(target) and os.path.getsize(target) > 0:
                break
            try:
                request = urllib.request.Request(url, headers={"User-Agent": "calibration-fetch"})
                with urllib.request.urlopen(request, timeout=120) as response, open(target + ".part", "wb") as f:
                    shutil.copyfileobj(response, f)
                os.replace(target + ".part", target)
            except OSError as error:
                print("retrying %s: %s" % (name, error))
                time.sleep(2 * (attempt + 1))
        if not os.path.exists(target):
            sys.exit("could not download %s" % name)
        if strip_gps(target):
            print("removed GPS from %s" % name)
        lines.append("| %s | %s | %s | %s | %s |" % (name, camera, covers, licence, page))
    with open(path("photos", "SOURCES.md"), "w") as f:
        f.write("\n".join(lines) + "\n")
    print("%d photos in %s" % (len(PHOTOS), path("photos")))


def strip_gps(file):
    """Empties a TIFF-based raw's GPS directory in place, so Lightroom has no location to look up
    (its address lookup asks in a dialog that stops the run). Returns whether there was one."""
    import struct
    with open(file, "r+b") as f:
        head = f.read(8)
        if head[:2] not in (b"II", b"MM"):
            return False
        end = "<" if head[:2] == b"II" else ">"
        ifd = struct.unpack(end + "I", head[4:8])[0]
        f.seek(ifd)
        count = struct.unpack(end + "H", f.read(2))[0]
        entries = f.read(count * 12)
        for i in range(count):
            tag, typ, n, value = struct.unpack_from(end + "HHII", entries, i * 12)
            if tag == 34853 and value:
                f.seek(value)
                if struct.unpack(end + "H", f.read(2))[0] == 0:
                    return False
                f.seek(value)
                f.write(struct.pack(end + "H", 0))
                return True
    return False


def wait_for(target, seconds, what):
    waited = 0
    while not os.path.exists(target):
        time.sleep(5)
        waited += 5
        try:
            with open(path("out", "status.json")) as f:
                print("\r" + f.read().strip()[:160], end="", flush=True)
        except OSError:
            pass
        if waited >= seconds:
            sys.exit("\ngave up waiting for %s after %ds" % (what, seconds))
    print()


def render(*args):
    python("jobs.py", ROOT, *args)
    for name in ("finished", "run-error.txt"):
        if os.path.exists(path("out", name)):
            os.remove(path("out", name))
    open(path("queue", "go"), "w").close()
    wait_for(path("out", "finished"), 48 * 3600, "the run to finish")
    if os.path.exists(path("out", "run-error.txt")):
        with open(path("out", "run-error.txt")) as f:
            print("run error: " + f.read(), file=sys.stderr)


def lightroom_executable():
    candidates = [
        os.path.join(os.environ.get("ProgramFiles", r"C:\Program Files"), "Adobe", "Adobe Lightroom Classic", "Lightroom.exe"),
    ] + glob.glob(os.path.join(os.environ.get("ProgramFiles", r"C:\Program Files"), "Adobe", "*Lightroom*", "Lightroom.exe"))
    for candidate in candidates:
        if os.path.exists(candidate):
            return candidate
    sys.exit("Lightroom.exe not found; set LIGHTROOM to its path")


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command == "setup":
        for d in ("photos", "sources", "queue", "out"):
            os.makedirs(path(d), exist_ok=True)
        os.makedirs(MODULES, exist_ok=True)
        plugin = os.path.join(MODULES, "OscuruRenders.lrplugin")
        shutil.rmtree(plugin, ignore_errors=True)
        shutil.copytree(os.path.join(HERE, "OscuruRenders.lrplugin"), plugin)
        print("plugin installed in %s" % MODULES)
        fetch_photos()
        python("make_chart.py", path("photos", PHOTOS[0][0]), path("sources", "chart.dng"), path("sources", "chart.json"))
        hald.make(path("sources", "hald8.tif"))
        python("profiles.py", ROOT)
    elif command == "start":
        if os.path.exists(path("out", "alive.json")):
            os.remove(path("out", "alive.json"))
        if WINDOWS:
            subprocess.Popen([os.environ.get("LIGHTROOM") or lightroom_executable()])
        else:
            subprocess.run(["open", "-a", "Adobe Lightroom Classic"], check=True)
        print("waiting for Lightroom Classic and the plugin (sign in and close any welcome screens if they show)")
        wait_for(path("out", "alive.json"), 900, "the plugin to load")
        with open(path("out", "alive.json")) as f:
            print(f.read())
        if os.path.exists(path("out", "alive-error.txt")):
            with open(path("out", "alive-error.txt")) as f:
                print("plugin error: " + f.read(), file=sys.stderr)
        with open(path("out", "presets.json")) as f:
            print("%d develop presets" % len(json.load(f)))
    elif command == "smoke":
        render("--smoke")
        python("check.py", ROOT, "--pixels", "1000")
    elif command == "full":
        python("profiles.py", ROOT)
        render()
        python("check.py", ROOT, "--pixels", "200")
    elif command == "cubes":
        os.makedirs(path("out", "cubes"), exist_ok=True)
        count = 0
        for tif in glob.glob(path("out", "renders", "hald__*.tif")):
            name = os.path.basename(tif)[len("hald__"):-len(".tif")]
            hald.to_cube(tif, path("out", "cubes", name + ".cube"), name)
            count += 1
        print("%d cubes in %s" % (count, path("out", "cubes")))
    elif command == "status":
        try:
            with open(path("out", "status.json")) as f:
                print(f.read())
        except OSError:
            print("no run yet")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
