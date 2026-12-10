"""Finds Adobe's profiles that carry a look (the creative profiles, and the Adobe Raw ones such as
Adobe Color) in Lightroom Classic and Camera Raw, and writes out/looks.json for jobs.py. Copies
each file to out/adobe-xmp/, to test Oscuru's reading of their colour tables against the renders.
Those copies are Adobe's data: they stay on this Mac and out of git.

    python3 -I profiles.py <root> [extra folders to search...]
"""
import json
import os
import re
import shutil
import sys

SEARCH = [
    # Mac
    "/Applications/Adobe Lightroom Classic",
    "/Library/Application Support/Adobe/CameraRaw",
    "~/Library/Application Support/Adobe/CameraRaw",
    # Windows
    os.path.join(os.environ.get("ProgramFiles", r"C:\Program Files"), "Adobe", "Adobe Lightroom Classic"),
    os.path.join(os.environ.get("ProgramData", r"C:\ProgramData"), "Adobe", "CameraRaw"),
    os.path.join(os.environ.get("APPDATA", "~"), "Adobe", "CameraRaw"),
]


def attribute_or_alt(text, name):
    m = re.search(r'crs:%s="([^"]*)"' % name, text)
    if m:
        return m.group(1)
    m = re.search(r"<crs:%s>\s*(?:<rdf:Alt>\s*<rdf:li[^>]*>)?([^<]*)<" % name, text)
    return m.group(1).strip() if m else None


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    root = os.path.expanduser(sys.argv[1])
    copies = os.path.join(root, "out", "adobe-xmp")
    looks, seen = [], set()
    for base in SEARCH + sys.argv[2:]:
        base = os.path.expanduser(base)
        for folder, _, files in os.walk(base):
            for name in files:
                if not name.lower().endswith(".xmp"):
                    continue
                path = os.path.join(folder, name)
                try:
                    with open(path, encoding="utf-8", errors="replace") as f:
                        text = f.read()
                except OSError:
                    continue
                if attribute_or_alt(text, "PresetType") != "Look":
                    continue
                uuid = attribute_or_alt(text, "UUID")
                look_name = attribute_or_alt(text, "Name") or os.path.splitext(name)[0]
                if not uuid or uuid in seen:
                    continue
                seen.add(uuid)
                group = attribute_or_alt(text, "Group") or os.path.basename(folder)
                safe = re.sub(r"[^A-Za-z0-9 ._-]+", "-", "%s - %s" % (group, look_name))
                os.makedirs(copies, exist_ok=True)
                shutil.copyfile(path, os.path.join(copies, safe + ".xmp"))
                looks.append({
                    "name": look_name,
                    "uuid": uuid,
                    "group": group,
                    "rgbTable": "RGBTable" in text,
                    "lookTable": "LookTable" in text,
                    "file": path,
                })
    looks.sort(key=lambda l: (l["group"], l["name"]))
    os.makedirs(os.path.join(root, "out"), exist_ok=True)
    with open(os.path.join(root, "out", "looks.json"), "w") as f:
        json.dump(looks, f, indent=1)
    print("%d profiles with looks (%d with RGB tables)" % (len(looks), sum(1 for l in looks if l["rgbTable"])))


if __name__ == "__main__":
    main()
