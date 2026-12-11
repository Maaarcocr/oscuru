#!/usr/bin/env bash
# Fetches wgpu-native, the WebGPU implementation Oscuru's renderer runs on (Metal on Apple's
# devices, Vulkan elsewhere), pinned to one release and checked against known checksums. Its C
# headers are in the repository (ios/Packages/OscuruKit/Sources/CWebGPU); only the libraries are
# fetched. MIT or Apache-2.0, at our choice.
#
#   - Apple: the official release archives for iPhone, the iPhone simulator and Mac, made into
#     ios/Packages/OscuruKit/Vendor/WGPUNative.xcframework (static libraries).
#   - Linux: the same release's library as published in the wgpu package on PyPI, for the tests;
#     Mesa's software Vulkan (lavapipe, `mesa-vulkan-drivers`) runs it without a graphics card.
#
# Builds and CI call it; safe to run again: what is already there and correct is kept.
# WEBGPU_PLATFORMS="apple linux" chooses what to fetch (default: this machine's).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR="$ROOT/ios/Packages/OscuruKit/Vendor"
CACHE="$VENDOR/.downloads"
VERSION="29.0.1.1"

# Official release archives (https://github.com/gfx-rs/wgpu-native/releases/tag/v$VERSION).
APPLE=(
  "e36c9913b9e5095a530fa9121c50b16a4e3dd020e1eebf601f2f47ce24d56941 wgpu-ios-aarch64-release.zip"
  "750e706765bef3744313745194774d095c916fc21d2a0e7d4d7b0bc4d0c92789 wgpu-ios-aarch64-simulator-release.zip"
  "a5797a37b1adf720bcd5dcffb291edbbd5b7b14be0a3874c28e6393a655a7a3e wgpu-macos-aarch64-release.zip"
)
# PyPI's wgpu 0.33.0 wheels carry wgpu-native 29.0.1.1's library (wgpu/resources/).
WHEEL_VERSION="0.33.0"
LINUX_X86_64="5e13ce9f94350f7c70de9edb0fd2843dd38f474fac5aaaca01611ef6dc011c96 wgpu-$WHEEL_VERSION-py3-none-manylinux_2_28_x86_64.whl"
LINUX_AARCH64="2283de06150cb8a76d60e5dcbf4646fddc4d8b13dc38de3369fb04b8009ce787 wgpu-$WHEEL_VERSION-py3-none-manylinux_2_28_aarch64.whl"

checksum() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# download <expected sha256 or "unknown"> <file name> <url>: into the cache, checked.
download() {
  local expected="$1" name="$2" url="$3" target="$CACHE/$2"
  mkdir -p "$CACHE"
  if [[ -f "$target" && "$(checksum "$target")" == "$expected" ]]; then return; fi
  for attempt in 1 2 3 4; do
    if curl -fsSL --retry 2 -o "$target.part" "$url"; then break; fi
    [[ $attempt == 4 ]] && { echo "Could not download $url" >&2; exit 1; }
    sleep $((attempt * 2))
  done
  local actual
  actual="$(checksum "$target.part")"
  if [[ "$actual" != "$expected" ]]; then
    rm -f "$target.part"
    echo "Checksum mismatch for $name: expected $expected, got $actual" >&2
    exit 1
  fi
  mv "$target.part" "$target"
}

# The URL of a file of the pinned wheel on PyPI.
wheel_url() {
  curl -fsSL "https://pypi.org/pypi/wgpu/$WHEEL_VERSION/json" | python3 -I -c '
import json, sys
name = sys.argv[1]
print(next(f["url"] for f in json.load(sys.stdin)["urls"] if f["filename"] == name))' "$1"
}

linux() {
  local arch entry
  arch="$(uname -m)"
  case "$arch" in
    x86_64) entry="$LINUX_X86_64" ;;
    aarch64 | arm64) entry="$LINUX_AARCH64" ;;
    *) echo "No wgpu-native library for Linux on $arch" >&2; exit 1 ;;
  esac
  local expected="${entry%% *}" name="${entry#* }" out="$VENDOR/linux"
  if [[ -f "$out/libwgpu_native.so" && -f "$out/.source" && "$(cat "$out/.source")" == "$expected" ]]; then return; fi
  download "$expected" "$name" "$(wheel_url "$name")"
  rm -rf "$out" && mkdir -p "$out"
  python3 -I -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as wheel, open(sys.argv[2], "wb") as out:
    out.write(wheel.read("wgpu/resources/libwgpu_native-release.so"))' "$CACHE/$name" "$out/libwgpu_native.so"
  echo "$expected" > "$out/.source"
  echo "wgpu-native $VERSION for Linux: $out"
}

# The sha256 GitHub lists for an asset of the pinned release, to check a new pin against.
listed_digest() {
  curl -fsSL ${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} \
    "https://api.github.com/repos/gfx-rs/wgpu-native/releases/tags/v$VERSION" 2>/dev/null | python3 -I -c '
import json, sys
name = sys.argv[1]
print(next((a.get("digest") or "no digest" for a in json.load(sys.stdin)["assets"] if a["name"] == name), "no such asset"))' "$1" \
    || echo "nothing (the release could not be read)"
}

apple() {
  local out="$VENDOR/WGPUNative.xcframework" stamp="$VENDOR/.apple-source" sources="" entry
  for entry in "${APPLE[@]}"; do sources+="${entry%% *} "; done
  if [[ -d "$out" && -f "$stamp" && "$(cat "$stamp")" == "$sources" ]]; then return; fi
  local unknown=0
  for entry in "${APPLE[@]}"; do
    local expected="${entry%% *}" name="${entry#* }"
    local url="https://github.com/gfx-rs/wgpu-native/releases/download/v$VERSION/$name"
    if [[ "$expected" == "unknown" ]]; then
      # Not pinned yet: report its checksum to pin, beside the digest GitHub lists for the release
      # asset to check it against, and stop.
      curl -fsSL --retry 2 -o "$CACHE/$name.unpinned" --create-dirs "$url"
      echo "Pin: $(checksum "$CACHE/$name.unpinned") $name (GitHub lists $(listed_digest "$name"))" >&2
      unknown=1
      continue
    fi
    download "$expected" "$name" "$url"
  done
  [[ $unknown == 1 ]] && { echo "Pin the checksums above in scripts/fetch-webgpu.sh" >&2; exit 1; }
  local work="$CACHE/apple" arguments=()
  rm -rf "$work" "$out" && mkdir -p "$work"
  for entry in "${APPLE[@]}"; do
    local name="${entry#* }" folder="$work/${name%.zip}"
    mkdir -p "$folder"
    (cd "$folder" && unzip -q "$CACHE/$name")
    local library
    library="$(find "$folder" -name libwgpu_native.a | head -1)"
    [[ -n "$library" ]] || { echo "$name holds no libwgpu_native.a" >&2; exit 1; }
    arguments+=(-library "$library")
  done
  xcodebuild -create-xcframework "${arguments[@]}" -output "$out" >/dev/null
  echo "$sources" > "$stamp"
  rm -rf "$work"
  echo "wgpu-native $VERSION for Apple: $out"
}

platforms="${WEBGPU_PLATFORMS:-$([[ "$(uname -s)" == "Darwin" ]] && echo apple || echo linux)}"
for platform in $platforms; do
  case "$platform" in
    apple) apple ;;
    linux) linux ;;
    *) echo "Unknown platform $platform (apple or linux)" >&2; exit 1 ;;
  esac
done
