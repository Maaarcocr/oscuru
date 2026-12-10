#!/bin/bash
# Downloads the test raw files into ~/oscuru-calibration/photos, and lists where each came from
# and its licence in photos/SOURCES.md. They are for calibration only: never commit them or ship
# them. raw.pixls.us files are CC0; PIXLS.US Play Raw files are Creative Commons as listed.
#
# The order sets the role: 01–04 get every sweep, 01–03 also the detail crops and the presets,
# and all of them the validation combinations. make-chart uses 08 (iPhone 13 Pro Max; the 17 Pro Max file has a border Oscuru's DNG code does not rewrite).
set -euo pipefail
ROOT="${OSCURU_CALIBRATION:-$HOME/oscuru-calibration}"
DEST="$ROOT/photos"
mkdir -p "$DEST"

PIXLS="https://discuss.pixls.us/uploads/short-url"
RAWPIXLS="https://raw.pixls.us/data/Apple"
# name | url | camera | what it covers | licence | page
PHOTOS=(
  "01-foliage-flowers.dng|$PIXLS/6myzwfisNbIB4gad13v8VQEoVrD.DNG|iPhone 17 Pro Max|greens, white petals, shade|CC BY-SA 4.0|https://discuss.pixls.us/t/57830"
  "02-colorchecker.dng|$RAWPIXLS/iPhone%208/RAW_2018_11_07_14_43_14_820_noflash.dng|iPhone 8|ColorChecker, paint chips|CC0|https://raw.pixls.us"
  "03-portrait-golden-hour.arw|$PIXLS/3FNjEQYshbhxgSk8GmWDy0pwwW5.ARW|Sony|skin, backlight, sunset sky|CC BY-SA 4.0|https://discuss.pixls.us/t/54881"
  "04-night-tower.dng|$PIXLS/bDiHaPAMq5ZnNYvIkyOpQGZNaL9.DNG|iPhone 11|night, saturated purple and blue light|CC BY-SA 4.0|https://discuss.pixls.us/t/27551"
  "05-lake-sky-proraw.dng|$RAWPIXLS/iPhone%2012%20Pro/IMG_1361.DNG|iPhone 12 Pro (ProRAW)|sky, reflections, dry grass|CC0|https://raw.pixls.us"
  "06-backlit-city.dng|$RAWPIXLS/iPhone%206s%20Plus/IMG_0853.DNG|iPhone 6s Plus|high contrast, sun in frame|CC0|https://raw.pixls.us"
  "07-pride-crowd.dng|$PIXLS/1mbxPud7YjGw9crOSvnWouaHrYG.DNG|unknown DNG|skin, saturated orange, crowd|CC BY-NC-SA 4.0|https://discuss.pixls.us/t/46225"
  "08-band-stage.dng|$PIXLS/2qHfSVNkD2gMZz6j1SRrNfjViIH.DNG|iPhone 13 Pro Max|harsh daylight, people, signage|CC BY-SA 4.0|https://discuss.pixls.us/t/51031"
  "09-summer-portrait.arw|$PIXLS/d3JuA2OONxBY9ssM104GkbfZzmJ.ARW|Sony a6000|skin in open shade, pink shirt|CC BY-SA 4.0|https://discuss.pixls.us/t/14077"
  "10-aerial-greens.dng|$RAWPIXLS/iPhone%207%20Plus/IMG_0739.DNG|iPhone 7 Plus|landscape greens, haze, clouds|CC0|https://raw.pixls.us"
  "11-mountain-lake.dng|$PIXLS/bWCEyhSxcdEBtPfjo38mGaNWBKY.dng|iPhone 12 Pro|blue water, sky, rock|CC BY-SA 4.0|https://discuss.pixls.us/t/45186"
  "12-building-hedge.dng|$RAWPIXLS/iPhone%20XS/IMG_1105.dng|iPhone XS|overcast, glass, foliage|CC0|https://raw.pixls.us"
  "13-indoor-laptop.dng|$RAWPIXLS/iPhone%20SE/A4973FFB-9CBD-4ED8-805D-E30F4AE08A95.dng|iPhone SE|indoor light, off-white|CC0|https://raw.pixls.us"
  "14-autumn-river.dng|$PIXLS/v2OVyuk0SviFrrWX8CCFR22xVS7.DNG|iPhone 13|autumn trees, haze, flat light|PIXLS.US Play Raw (licence not stated)|https://discuss.pixls.us/t/56143"
)

{
  echo "# Test photos"
  echo
  echo "Calibration only: not for git or the app."
  echo
  echo "| File | Camera | Covers | Licence | From |"
  echo "| --- | --- | --- | --- | --- |"
} > "$DEST/SOURCES.md"
for entry in "${PHOTOS[@]}"; do
  IFS='|' read -r name url camera covers licence page <<< "$entry"
  if [ ! -s "$DEST/$name" ]; then
    for attempt in 1 2 3 4; do
      curl -fsSL -o "$DEST/$name.part" "$url" && mv "$DEST/$name.part" "$DEST/$name" && break
      sleep $((attempt * 2))
    done
  fi
  [ -s "$DEST/$name" ] || { echo "could not download $name" >&2; exit 1; }
  echo "| $name | $camera | $covers | $licence | $page |" >> "$DEST/SOURCES.md"
done
echo "$(ls "$DEST" | grep -vc SOURCES.md) photos in $DEST"
