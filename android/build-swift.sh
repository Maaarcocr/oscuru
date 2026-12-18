#!/usr/bin/env bash
# Builds Oscuru's shared Swift for Android (OscuruAndroid: liboscuru.so) and puts it in the app,
# with the Swift runtime it needs, the NDK's C++ runtime, wgpu-native, and the package's files
# (camera colour library, kernels) as assets.
#
#   ANDROID_NDK_HOME=... ./android/build-swift.sh [x86_64] [aarch64]     (default: both)
#
# Needs Swift 6.4.4 and its SDK for Android (`swift sdk install`, then the bundle's
# scripts/setup-android-sdk.sh), as the CI `android` job installs them, and
# WEBGPU_PLATFORMS=android ./scripts/fetch-webgpu.sh (which builds wgpu-native, so needs rustup).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENDOR="$HERE/../ios/Packages/OscuruKit/Vendor"
APP="$HERE/app/src/main"
: "${ANDROID_NDK_HOME:?set ANDROID_NDK_HOME to the Android NDK (r28c)}"
SDK="$(swift sdk list | grep -m1 android)"
SDKS="${SWIFT_SDKS:-$HOME/.swiftpm/swift-sdks}"
NDK_LIB="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib"
READELF="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-readelf"

for arch in "${@:-x86_64 aarch64}"; do
  case "$arch" in
    x86_64) abi=x86_64 ;;
    aarch64) abi=arm64-v8a ;;
    *) echo "Unknown architecture $arch (x86_64 or aarch64)" >&2; exit 1 ;;
  esac
  swift build --package-path "$HERE/OscuruAndroid" -c release --swift-sdk "$arch-unknown-linux-android28" --product oscuru \
    -Xlinker -L"$VENDOR/android-$arch"
  products="$HERE/OscuruAndroid/.build/out/Products/Release-android-$arch"
  [[ -d "$products" ]] || products="$HERE/OscuruAndroid/.build/$arch-unknown-linux-android28/release"
  runtime="$(find "$SDKS" -type d -path "*swift-resources/usr/lib/swift-$arch/android" | head -1)"
  out="$APP/jniLibs/$abi"
  rm -rf "$out" && mkdir -p "$out"
  cp "$products/liboscuru.so" "$VENDOR/android-$arch/libwgpu_native.so" "$NDK_LIB/$arch-linux-android/libc++_shared.so" "$out/"
  # Swift's runtime: only the libraries liboscuru.so needs, and theirs.
  python3 -I - "$out/liboscuru.so" "$runtime" "$out" "$READELF" <<'PY'
import os, shutil, subprocess, sys
lib, runtime, out, readelf = sys.argv[1:]
todo, seen = [lib], set()
while todo:
    dynamic = subprocess.run([readelf, "-d", todo.pop()], capture_output=True, text=True, check=True).stdout
    for line in dynamic.splitlines():
        if "(NEEDED)" not in line:
            continue
        name = line.split("[", 1)[1].split("]", 1)[0]
        if name in seen or not os.path.exists(os.path.join(runtime, name)):
            continue
        seen.add(name)
        shutil.copy(os.path.join(runtime, name), out)
        todo.append(os.path.join(runtime, name))
PY
  # The package's files, as Resources' FolderResources reads them: <module>/<name>.
  rm -rf "$APP/assets/oscuru" && mkdir -p "$APP/assets/oscuru"
  for module in OscuruCore OscuruGPU OscuruRaw; do
    mkdir -p "$APP/assets/oscuru/$module"
    (cd "$products/OscuruKit_$module.bundle" && find . -type f ! -name Info.plist -exec cp --parents {} "$APP/assets/oscuru/$module/" \;)
  done
  echo "Oscuru for $abi: $out"
done
