#!/usr/bin/env bash
# Fetches the on-device model the assistant's depth ranges use, in Apple's Core ML conversion on
# Hugging Face (Apache-2.0), pinned to one revision and checked against known checksums. It only finds
# what is in a photo; it never generates pixels.
#   - Depth Anything V2 small, 8-bit (apple/coreml-depth-anything-v2-small, about 25 MB): how far each
#     part of a photo is, for depth ranges.
# (Selecting an object by tapping it is Vision's own, which iOS downloads when first wanted.)
#
# The packages go to ios/ModelSources. On macOS they are also compiled into ios/Models, which the app
# bundles. Both folders are ignored by git. Safe to run again: files that are already there and
# correct are kept.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCES="$ROOT/ios/ModelSources"
COMPILED="$ROOT/ios/Models"

DEPTH=(
  "5530317f2a7c4318b34efd9855694480a78122d8be89e703278b0f7b9337dbdc DepthAnythingV2SmallF16P8.mlpackage/Manifest.json"
  "da3f4c6a8be93a439b1bc56ba57074c09f270b3d28052d798bc106d1259e5a1d DepthAnythingV2SmallF16P8.mlpackage/Data/com.apple.CoreML/model.mlmodel"
  "660a57cf7becfeac080a9bb02a263be59fd57b5c4d17ff8912833bc8b6edae04 DepthAnythingV2SmallF16P8.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
)

checksum() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

fetch() {
  local repository="$1" revision="$2"
  shift 2
  for entry in "$@"; do
    expected="${entry%% *}"
    path="${entry#* }"
    target="$SOURCES/$path"
    if [[ -f "$target" && "$(checksum "$target")" == "$expected" ]]; then continue; fi
    mkdir -p "$(dirname "$target")"
    for attempt in 1 2 3 4; do
      if curl -fsSL --retry 2 -o "$target.part" "https://huggingface.co/$repository/resolve/$revision/$path"; then break; fi
      [[ $attempt == 4 ]] && { echo "Could not download $path" >&2; exit 1; }
      sleep $((attempt * 2))
    done
    actual="$(checksum "$target.part")"
    if [[ "$actual" != "$expected" ]]; then
      rm -f "$target.part"
      echo "Checksum mismatch for $path: expected $expected, got $actual" >&2
      exit 1
    fi
    mv "$target.part" "$target"
  done
}

fetch "apple/coreml-depth-anything-v2-small" "cfef6f6f2a70783dedc0bfae40cecbc2052285d3" "${DEPTH[@]}"
echo "Model sources: $SOURCES"

if [[ "$(uname -s)" == "Darwin" ]]; then
  mkdir -p "$COMPILED"
  for package in "$SOURCES"/*.mlpackage; do
    name="$(basename "$package" .mlpackage)"
    # Compiled once per checksum of its weights, so a changed model is compiled again.
    stamp="$COMPILED/$name.mlmodelc/.source"
    weights="$(checksum "$package/Data/com.apple.CoreML/weights/weight.bin")"
    if [[ -f "$stamp" && "$(cat "$stamp")" == "$weights" ]]; then continue; fi
    rm -rf "$COMPILED/$name.mlmodelc"
    xcrun coremlcompiler compile "$package" "$COMPILED" >/dev/null
    echo "$weights" > "$stamp"
  done
  echo "Compiled models: $COMPILED"
fi
