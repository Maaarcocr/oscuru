#!/bin/bash
# Renders Oscuru's calibration set in Lightroom Classic, on a Mac. See README.md.
#
#   tools/lightroom/run.sh setup    folders, the plugin, the chart DNG, the HALD, Adobe's look profiles
#   tools/lightroom/run.sh start    opens Lightroom Classic and waits for the plugin to say it is alive
#   tools/lightroom/run.sh smoke    a few renders of every kind, then the checks
#   tools/lightroom/run.sh full     everything, then the checks (restartable: done renders are kept)
#   tools/lightroom/run.sh cubes    .cube files from every HALD render
#   tools/lightroom/run.sh status   how far the current run is
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${OSCURU_CALIBRATION:-$HOME/oscuru-calibration}"
MODULES="$HOME/Library/Application Support/Adobe/Lightroom/Modules"
APP="Adobe Lightroom Classic"

wait_for() { # file, seconds, what
  local waited=0
  until [ -e "$1" ]; do
    sleep 5; waited=$((waited + 5))
    if [ -f "$ROOT/out/status.json" ]; then printf '\r%s' "$(cat "$ROOT/out/status.json")"; fi
    if [ "$waited" -ge "$2" ]; then echo; echo "gave up waiting for $3 after ${2}s" >&2; exit 1; fi
  done
  echo
}

render() { # jobs.py arguments...
  python3 -I "$HERE/jobs.py" "$ROOT" "$@"
  rm -f "$ROOT/out/finished" "$ROOT/out/run-error.txt"
  touch "$ROOT/queue/go"
  wait_for "$ROOT/out/finished" $((48 * 3600)) "the run to finish"
  if [ -f "$ROOT/out/run-error.txt" ]; then echo "run error: $(cat "$ROOT/out/run-error.txt")" >&2; fi
}

case "${1:-}" in
  setup)
    mkdir -p "$ROOT/photos" "$ROOT/sources" "$ROOT/queue" "$ROOT/out" "$MODULES"
    rm -rf "$MODULES/OscuruRenders.lrplugin"
    cp -R "$HERE/OscuruRenders.lrplugin" "$MODULES/"
    first="$(ls "$ROOT"/photos/*.[dD][nN][gG] 2>/dev/null | head -1 || true)"
    if [ -z "$first" ]; then echo "put the test photos (iPhone DNGs) in $ROOT/photos first" >&2; exit 1; fi
    echo "photos: $(ls "$ROOT"/photos/*.[dD][nN][gG] | wc -l | tr -d ' ')"
    # The chart needs a DNG without lens corrections in pixels; try each photo until one works.
    (cd "$HERE/chart" && swift build -c release >/dev/null)
    made=""
    for photo in "$ROOT"/photos/*.[dD][nN][gG]; do
      if "$HERE/chart/.build/release/make-chart" "$photo" "$ROOT/sources/chart.dng" "$ROOT/sources/chart.json"; then made=1; break; fi
    done
    [ -n "$made" ] || echo "warning: no photo could carry the chart; the run goes on without it" >&2
    python3 -I "$HERE/hald.py" make "$ROOT/sources/hald8.tif"
    python3 -I "$HERE/profiles.py" "$ROOT"
    echo "plugin installed in $MODULES"
    ;;
  start)
    rm -f "$ROOT/out/alive.json"
    open -a "$APP"
    echo "waiting for Lightroom Classic and the plugin (sign in and close any welcome screens if they show)"
    wait_for "$ROOT/out/alive.json" 900 "the plugin to load"
    cat "$ROOT/out/alive.json"; echo
    [ -f "$ROOT/out/alive-error.txt" ] && cat "$ROOT/out/alive-error.txt" >&2
    python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))), "develop presets")' "$ROOT/out/presets.json"
    ;;
  smoke)
    render --smoke
    python3 -I "$HERE/check.py" "$ROOT" --pixels 1000
    ;;
  full)
    python3 -I "$HERE/profiles.py" "$ROOT"
    render
    python3 -I "$HERE/check.py" "$ROOT" --pixels 200
    ;;
  cubes)
    mkdir -p "$ROOT/out/cubes"
    for tif in "$ROOT"/out/renders/hald__*.tif; do
      name="$(basename "$tif" .tif)"
      python3 -I "$HERE/hald.py" cube "$tif" "$ROOT/out/cubes/${name#hald__}.cube" "${name#hald__}"
    done
    echo "$(ls "$ROOT"/out/cubes | wc -l | tr -d ' ') cubes in $ROOT/out/cubes"
    ;;
  status)
    cat "$ROOT/out/status.json" 2>/dev/null || echo "no run yet"; echo
    ;;
  *)
    sed -n '2,10p' "$0"; exit 2
    ;;
esac
