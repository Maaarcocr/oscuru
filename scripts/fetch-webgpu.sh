#!/usr/bin/env bash
# Fetches the engine dependencies, including QuickJS-ng for scripts, LibRaw for camera files and
# wgpu-native, the WebGPU implementation Oscuru's renderer runs on (Metal on Apple's
# devices, Vulkan elsewhere), pinned to one release and checked against known checksums. Its C
# headers are in the repository (ios/Packages/OscuruKit/Sources/CWebGPU); only the libraries are
# fetched. MIT or Apache-2.0, at our choice.
#
#   - Apple: the official release archives for iPhone, the iPhone simulator and Mac, made into
#     ios/Packages/OscuruKit/Vendor/WGPUNative.xcframework (static libraries).
#   - Linux: the same release's library as published in the wgpu package on PyPI, for the tests;
#     Mesa's software Vulkan (lavapipe, `mesa-vulkan-drivers`) runs it without a graphics card.
#   - Android: the same release built from source with our pipeline-cache patch
#     (scripts/wgpu-native/), for arm64 phones and the x86_64 emulator, into Vendor/android-aarch64
#     and Vendor/android-x86_64, for the app and for cross-building the modules with Swift's Android SDK.
#
# Builds and CI call it; safe to run again: what is already there and correct is kept.
# WEBGPU_PLATFORMS="apple linux android" chooses what to fetch (default: this machine's).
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

# wheel_url <file name> [package] [version]: the URL of a file of a pinned wheel on PyPI.
wheel_url() {
  curl -fsSL "https://pypi.org/pypi/${2:-wgpu}/${3:-$WHEEL_VERSION}/json" | python3 -I -c '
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

# ONNX Runtime for Linux, which runs the mask models' tests (OscuruONNX). The library from
# Microsoft's onnxruntime wheel on PyPI (MIT); it needs only the C and C++ runtimes. OscuruONNX
# opens it at run time, so builds don't need it.
ORT_VERSION="1.29.0"
ORT_X86_64="e2128f31f449e922c62dbe5d8b6b7b079f0bcaf2d56a102fa203cb6e5bb5ab19 onnxruntime-$ORT_VERSION-cp313-cp313-manylinux_2_28_x86_64.whl"
ORT_AARCH64="d67673c5367727860922c5262d724472f1b5539fb7ccf4c81a638f9b71719803 onnxruntime-$ORT_VERSION-cp313-cp313-manylinux_2_28_aarch64.whl"

onnxruntime() {
  local entry
  case "$(uname -m)" in
    x86_64) entry="$ORT_X86_64" ;;
    aarch64 | arm64) entry="$ORT_AARCH64" ;;
    *) echo "No ONNX Runtime library for Linux on $(uname -m)" >&2; exit 1 ;;
  esac
  local expected="${entry%% *}" name="${entry#* }" out="$VENDOR/onnxruntime"
  if [[ -f "$out/libonnxruntime.so" && -f "$out/.source" && "$(cat "$out/.source")" == "$expected" ]]; then return; fi
  download "$expected" "$name" "$(wheel_url "$name" onnxruntime "$ORT_VERSION")"
  rm -rf "$out" && mkdir -p "$out"
  python3 -I -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as wheel, open(sys.argv[2], "wb") as out:
    out.write(wheel.read("onnxruntime/capi/libonnxruntime.so." + sys.argv[3]))' "$CACHE/$name" "$out/libonnxruntime.so" "$ORT_VERSION"
  echo "$expected" > "$out/.source"
  echo "ONNX Runtime $ORT_VERSION for Linux: $out"
}

# ONNX Runtime for iPhone, linked into the app (an app may not load libraries of its own): the
# static library Microsoft publishes inside its NuGet package (MIT), the same release as Linux's,
# with Core ML's execution provider. It comes as frameworks around static archives, which Xcode
# would copy into the app (and App Store Connect refuses); repackaged as a library XCFramework
# (device and simulator), it is only linked in.
ORT_NUGET="4557021fec4da3924e2e12ff44b1cc50b176de0d2c5c7daa89ab11c208b3a454 microsoft.ml.onnxruntime.$ORT_VERSION.nupkg"

onnxruntime_apple() {
  local expected="${ORT_NUGET%% *}" name="${ORT_NUGET#* }" out="$VENDOR/onnxruntime.xcframework" stamp="$VENDOR/.onnxruntime-apple-source"
  if [[ -d "$out" && -f "$stamp" && "$(cat "$stamp")" == "$expected library and Mac" ]]; then return; fi
  download "$expected" "$name" "https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/$ORT_VERSION/$name"
  local work="$CACHE/onnxruntime-apple"
  rm -rf "$work" "$out" && mkdir -p "$work"
  (cd "$work" && unzip -q "$CACHE/$name" runtimes/ios/native/onnxruntime.xcframework.zip && unzip -q runtimes/ios/native/onnxruntime.xcframework.zip)
  local slice
  for slice in ios-arm64 ios-arm64_x86_64-simulator; do
    local binary="$work/onnxruntime.xcframework/$slice/onnxruntime.framework/onnxruntime"
    [[ -f "$binary" ]] || { echo "$name holds no $slice ONNX Runtime" >&2; exit 1; }
    mkdir -p "$out/$slice"
    cp "$binary" "$out/$slice/libonnxruntime.a"
  done
  cat > "$out/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
		<dict>
			<key>BinaryPath</key>
			<string>libonnxruntime.a</string>
			<key>LibraryIdentifier</key>
			<string>ios-arm64</string>
			<key>LibraryPath</key>
			<string>libonnxruntime.a</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>arm64</string>
			</array>
			<key>SupportedPlatform</key>
			<string>ios</string>
		</dict>
		<dict>
			<key>BinaryPath</key>
			<string>libonnxruntime.a</string>
			<key>LibraryIdentifier</key>
			<string>ios-arm64_x86_64-simulator</string>
			<key>LibraryPath</key>
			<string>libonnxruntime.a</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>arm64</string>
				<string>x86_64</string>
			</array>
			<key>SupportedPlatform</key>
			<string>ios</string>
			<key>SupportedPlatformVariant</key>
			<string>simulator</string>
		</dict>
	</array>
	<key>CFBundlePackageType</key>
	<string>XFWK</string>
	<key>XCFrameworkFormatVersion</key>
	<string>1.0</string>
</dict>
</plist>
PLIST
  # The Mac's, for the package's tests (loaded when first wanted, as on Linux).
  (cd "$work" && unzip -q "$CACHE/$name" runtimes/osx-arm64/native/libonnxruntime.dylib)
  mkdir -p "$VENDOR/onnxruntime"
  mv "$work/runtimes/osx-arm64/native/libonnxruntime.dylib" "$VENDOR/onnxruntime/libonnxruntime.dylib"
  rm -rf "$work"
  echo "$expected library and Mac" > "$stamp"
  echo "ONNX Runtime $ORT_VERSION for iPhone: $out"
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

android() {
  # Built from the release's source with scripts/wgpu-native/pipeline-cache.patch, which adds what
  # the official builds lack: pipeline caches, so the phone keeps the renderer's compiled kernels
  # between launches instead of its driver compiling them for seconds at each start.
  # arm64 for phones, x86_64 for the emulator on a PC. Needs git, rustup (the release pins its Rust
  # in rust-toolchain.toml) and ANDROID_NDK_HOME (r28c).
  local commit="6aed50955d934ac36049ba8d002034841633ae02" patch="$ROOT/scripts/wgpu-native/pipeline-cache.patch"
  local stamp="$commit $(checksum "$patch")" arch src="$CACHE/wgpu-native-$VERSION"
  for arch in aarch64 x86_64; do
    local out="$VENDOR/android-$arch"
    [[ -f "$out/libwgpu_native.so" && -f "$out/.source" && "$(cat "$out/.source")" == "$stamp" ]] && continue
    : "${ANDROID_NDK_HOME:?set ANDROID_NDK_HOME to the Android NDK (r28c) to build wgpu-native for Android}"
    if [[ "$(git -C "$src" rev-parse HEAD 2>/dev/null)" != "$commit" ]]; then
      rm -rf "$src" && mkdir -p "$CACHE"
      git clone -q --depth 1 --branch "v$VERSION" --recurse-submodules --shallow-submodules https://github.com/gfx-rs/wgpu-native.git "$src"
      [[ "$(git -C "$src" rev-parse HEAD)" == "$commit" ]] || { echo "wgpu-native v$VERSION is not commit $commit" >&2; exit 1; }
    fi
    git -C "$src" checkout -q -- . && git -C "$src" apply "$patch"
    local tools="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64" target="$arch-linux-android"
    local env_target="${target//-/_}" upper
    upper="$(echo "$env_target" | tr '[:lower:]' '[:upper:]')"
    (cd "$src" && rustup target add "$target" >/dev/null && env \
      "CC_$env_target=$tools/bin/${target}28-clang" "AR_$env_target=$tools/bin/llvm-ar" \
      "CARGO_TARGET_${upper}_LINKER=$tools/bin/${target}28-clang" \
      "BINDGEN_EXTRA_CLANG_ARGS_$env_target=--target=${target}28 --sysroot=$tools/sysroot" \
      "LIBCLANG_PATH=${LIBCLANG_PATH:-$tools/lib}" \
      cargo build --locked --release --target "$target")
    rm -rf "$out" && mkdir -p "$out"
    cp "$src/target/$target/release/libwgpu_native.so" "$out/"
    echo "$stamp" > "$out/.source"
    echo "wgpu-native $VERSION with pipeline caches for Android ($arch): $out"
  done
}

# Camera files other than DNG. Build only the objects in the upstream unpack-only
# makefile. No LibRaw development, image writing, demosaic or colour processing.
camera_raw() {
  local archive=LibRaw-0.22.3.tar.gz
  local sha=789f3c33466210a1a0907f747a97c715d21bbf4af712f257fcbbd90111b227e4
  local url="https://www.libraw.org/data/$archive"
  local out="$ROOT/ios/Packages/OscuruKit/Sources/CUnpack/LibRaw"
  local notice="$ROOT/ios/App/Resources/LibRaw.txt"
  if [[ -f "$out/.sha256" && "$(cat "$out/.sha256")" == "$sha" && -f "$notice" ]]; then return; fi
  download "$sha" "$archive" "$url"
  local work
  work="$(mktemp -d "$CACHE/camera-raw.XXXXXX")"
  tar -xzf "$CACHE/$archive" -C "$work"
  local source="$work/LibRaw-0.22.3"
  python3 -I - "$source" "$out" <<'PY'
from pathlib import Path
import re
import shutil
import sys

source, dest = map(Path, sys.argv[1:])
makefile = (source / "Makefile.devel.noppr2i").read_text()
objects = set(re.findall(r"object/(\w+)\.o", makefile.split("LIB_OBJECTS=", 1)[1].split("\n\n", 1)[0]))
build = source.parent / "unpack"
for headers in ("internal", "libraw"):
    shutil.copytree(source / headers, build / headers)
for path in (source / "src").rglob("*.cpp"):
    if path.stem in objects:
        objects.remove(path.stem)
        target = build / path.relative_to(source)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)
if objects or not (build / "src/decoders/unpack.cpp").exists():
    sys.exit("Incomplete LibRaw sources")
if dest.exists():
    if not (dest / ".sha256").is_file():
        sys.exit(f"Unrecognized source directory at {dest}")
    dest.rename(source.parent / "previous")
shutil.move(build, dest)
PY
  {
    printf 'LibRaw 0.22.3, unmodified unpacker sources under CDDL 1.0\nSource code: %s\n\n' "$url"
    cat "$source/COPYRIGHT" "$source/LICENSE.CDDL"
    head -n 33 "$source/src/x3f/x3f_utils_patched.cpp"
  } > "$notice"
  echo "$sha" > "$out/.sha256"
}
# The interpreter only. Leave out quickjs-libc, the CLI, module loaders and OS helpers.
quickjs() {
  local version=0.18.0
  local sha=28bcd89aa3683fd2a946537e5ce3f11cc46b5cbf3383c7561aaef3df5ff9f1dd
  local archive="quickjs-ng-$version.tar.gz"
  local out="$ROOT/ios/Packages/OscuruKit/Sources/CQuickJS/QuickJS"
  local notice="$ROOT/ios/App/Resources/QuickJS.txt"
  if [[ -f "$out/.sha256" && "$(cat "$out/.sha256")" == "$sha" && -f "$notice" ]]; then return; fi
  download "$sha" "$archive" "https://codeload.github.com/quickjs-ng/quickjs/tar.gz/refs/tags/v$version"
  local work
  work="$(mktemp -d "$CACHE/quickjs.XXXXXX")"
  tar -xzf "$CACHE/$archive" -C "$work"
  local source="$work/quickjs-$version"
  mkdir "$work/core"
  cp "$source/"{quickjs,dtoa,libregexp,libunicode}.c "$source/"*.h "$work/core/"
  cp "$source/LICENSE" "$notice"
  echo "$sha" > "$work/core/.sha256"
  if [[ -f "$out/.sha256" ]]; then mv "$out" "$work/previous"; fi
  mv "$work/core" "$out"
  rm -rf "$work"
}
camera_raw
quickjs

platforms="${WEBGPU_PLATFORMS:-$([[ "$(uname -s)" == "Darwin" ]] && echo apple || echo linux)}"
for platform in $platforms; do
  case "$platform" in
    apple) apple; onnxruntime_apple ;;
    linux) linux; onnxruntime ;;
    android) android ;;
    *) echo "Unknown platform $platform (apple, linux or android)" >&2; exit 1 ;;
  esac
done
