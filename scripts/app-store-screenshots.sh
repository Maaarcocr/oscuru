#!/usr/bin/env bash
# The App Store's screenshots: the AppStoreScreenshots UI test (real photos from ios/Tests/Showcase,
# a played-back model) on the largest iPhone simulator, with the status bar Apple's own screenshots
# show, once per shipped language. The captures land in ios/build/app-store/<language>/<name>.png;
# scripts/app-store/compose.mjs puts the captions on them.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Screenshots need macOS, Xcode, and an installed iPhone simulator runtime." >&2
  exit 1
fi
for tool in xcodegen xcodebuild xcrun python3; do
  command -v "$tool" >/dev/null || { echo "Missing required tool: $tool" >&2; exit 1; }
done
if [[ -z "${SIMULATOR_UDID:-}" ]]; then
  SDK_VERSION="$(xcrun --sdk iphonesimulator --show-sdk-version)"
  export SDK_VERSION
  SIMULATOR_UDID="$(xcrun simctl list devices available -j | python3 -c '
import json, os, re, sys
def version(value):
    return tuple(int(part) for part in re.findall(r"\d+", value))
sdk = version(os.environ["SDK_VERSION"])
catalog = json.load(sys.stdin)["devices"]
# The 6.9-inch display the App Store asks for: the newest Pro Max on the newest runtime.
choices = [(runtime, device) for runtime, devices in catalog.items()
           if "iOS" in runtime and version(runtime.split("iOS-")[-1]) <= sdk
           for device in devices if device.get("isAvailable") and re.fullmatch(r"iPhone \d+ Pro Max", device["name"])]
if not choices:
    raise SystemExit("No iPhone Pro Max simulator; add one in Xcode (Window > Devices and Simulators)")
choices.sort(key=lambda pair: (version(pair[1]["name"]), version(pair[0].split("iOS-")[-1])), reverse=True)
print(choices[0][1]["name"], "on", choices[0][0].split(".")[-1], file=sys.stderr)
print(choices[0][1]["udid"])
')"
fi
xcrun simctl boot "$SIMULATOR_UDID" 2>/dev/null || true
xcrun simctl bootstatus "$SIMULATOR_UDID" -b
# 9:41, full signal, a full battery (not charging: a charging one shows green with a bolt).
xcrun simctl status_bar "$SIMULATOR_UDID" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
  --cellularMode active --cellularBars 4 --operatorName "" --batteryState discharging --batteryLevel 100
"$ROOT/scripts/fetch-models.sh"
"$ROOT/scripts/fetch-webgpu.sh"
(cd ios && xcodegen generate)
OUT="$ROOT/ios/build/app-store"
rm -rf "$OUT"
mkdir -p "$OUT"
for run in en:US it:IT; do
  IFS=: read -r LANGUAGE REGION <<<"$run"
  RESULT="$ROOT/ios/build/AppStore-$LANGUAGE.xcresult"
  rm -rf "$RESULT"
  TEST_RUNNER_OSCURU_SCREENSHOTS="$LANGUAGE" xcodebuild test \
    -project ios/Oscuru.xcodeproj \
    -scheme Oscuru \
    -configuration Debug \
    -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
    -derivedDataPath "$ROOT/ios/DerivedData" \
    -resultBundlePath "$RESULT" \
    -testLanguage "$LANGUAGE" \
    -testRegion "$REGION" \
    -only-testing:OscuruUITests/AppStoreScreenshots \
    CODE_SIGNING_ALLOWED=NO
  EXPORT="$ROOT/ios/build/app-store-export-$LANGUAGE"
  rm -rf "$EXPORT"
  xcrun xcresulttool export attachments --path "$RESULT" --output-path "$EXPORT"
  # Each capture under the name the test gave it.
  mkdir -p "$OUT/$LANGUAGE"
  python3 - "$EXPORT" "$OUT/$LANGUAGE" <<'PY'
import json, shutil, sys
from pathlib import Path
export, out = Path(sys.argv[1]), Path(sys.argv[2])
count = 0
for test in json.loads((export / "manifest.json").read_text()):
    for attachment in test["attachments"]:
        name = attachment["suggestedHumanReadableName"].split("_0_")[0]
        shutil.copy(export / attachment["exportedFileName"], out / f"{name}.png")
        count += 1
if count == 0:
    raise SystemExit("No screenshots were kept")
print(f"{count} screenshots in {out}")
PY
done
xcrun simctl status_bar "$SIMULATOR_UDID" clear
