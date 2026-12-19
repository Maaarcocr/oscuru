#!/usr/bin/env bash
# Fetches the on-device model the assistant's depth ranges use, in Apple's Core ML conversion on
# Hugging Face (Apache-2.0), pinned to one revision and checked against known checksums. It only finds
# what is in a photo; it never generates pixels.
#   - Depth Anything V2 small, 8-bit (apple/coreml-depth-anything-v2-small, about 25 MB): how far each
#     part of a photo is, for depth ranges.
# (Selecting an object by tapping it is Vision's own, which iOS downloads when first wanted.)
#
# Also SAM 3.1 (Meta, SAM License), the app's masks (`SAM3Finder`), exported at 672 × 672 with 4-bit
# weights, from Oscuru's own public bucket (models.oscuru.com, Cloudflare R2; SAM3_URL and
# SAM3_COREML_URL to change it), checked against known checksums. On macOS, what the app bundles:
# the image pass and the detector as Core ML models for the graphics chip (SAM3ImagePass and
# SAM3DetectPass, about 270 MB, compiled into ios/Models like the depth model), and tap.onnx,
# prompts.bin and the licence in ios/Models/SAM3. Elsewhere the ONNX files for all of it,
# image.onnx (+ _data) and detect.onnx (+ _data) too (about 370 MB), into ios/ModelSources/onnx/sam3,
# for the tests. SAM3_MODELS=0 leaves it out (CI's UI tests, where the app falls back to Vision).
#
# With ONNX (the default on Linux, or ONNX_MODELS=1), also the models Oscuru carries for masks
# (`ONNXFinder`, chosen by their scores on ios/Tests/MaskReference), into ios/ModelSources/onnx:
#   - BiRefNet-V2 lite (MIT, about 145 MB): the subject.
#   - RF-DETR segmentation small (Apache-2.0, about 125 MB; an ONNX export checked against our own):
#     people.
#   - SAM 2.1 small (Apache-2.0, about 185 MB): a tapped object.
#   - SkySeg (MIT, about 175 MB): the sky.
#   - Depth Anything V2 small (Apache-2.0, about 100 MB): depth.
#
# With --android, only SAM 3.1 for Android's masks (Masks.kt): the same model as LiteRT files (8-bit
# weights, about 540 MB, SAM_ANDROID_URL to change where from), into the app's install-time asset
# pack, android/masks/src/main/assets/sam31.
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

# fetch_into <folder> <repository> <revision> <"sha256 path">...: each file of the repository at
# that revision into the folder, checked.
fetch_into() {
  local folder="$1"
  fetch_from "$folder" "https://huggingface.co/$2/resolve/$3" "${@:4}"
}

# fetch_from <folder> <url> <"sha256 path">...: each file under the URL into the folder, checked.
fetch_from() {
  local folder="$1" base="$2"
  shift 2
  for entry in "$@"; do
    expected="${entry%% *}"
    path="${entry#* }"
    target="$folder/$path"
    if [[ -f "$target" && "$(checksum "$target")" == "$expected" ]]; then continue; fi
    mkdir -p "$(dirname "$target")"
    for attempt in 1 2 3 4; do
      if curl -fsSL --retry 2 -o "$target.part" "$base/$path"; then break; fi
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

fetch() {
  fetch_into "$SOURCES" "$@"
}

SAM3_URL="${SAM3_URL:-https://models.oscuru.com/sam31-phone-v1}"
# What the app runs on ONNX Runtime (taps), with the prompts and the licence.
SAM3_APP=(
  "bb3df1c9381a1ea92a5c165a22936ed13a99760a233106d3d90cf9596cf3b01b tap.onnx"
  "1c3e559929311a44ad038042141a55f67a2b73533d762e3e1425cb9478ea68ca prompts.bin"
  "bec48f70bd37bf8280a9d1ebf01642d26086f6122ba735baa08fe03c5a6e7448 SAM-LICENSE.txt"
)
SAM3=(
  "1ae72b4948694527e517f745761530bca41977992c800aa38ebda0a11378fd8b image.onnx"
  "97d33e99b506d88b82c85907e019ca4f2a716c79d2a130e1dbf970d2a433077c image.onnx_data"
  "c21dab7ebcd28372180cce18fcee25ffe2764a6158627c21a8be329bc5fec873 detect.onnx"
  "78aefee2bc3e3c39d5403a58f9611db51ec620cd797c31413b9221134499a527 detect.onnx_data"
  "${SAM3_APP[@]}"
)
# The image pass and the detector as Core ML models, for the iPhone's graphics chip.
SAM3_COREML_URL="${SAM3_COREML_URL:-https://models.oscuru.com/sam31-coreml-v2}"
SAM3_COREML=(
  "1ec055bf473b7dc7b5cf5c9cf1555c3b71d4b97f4d5387eed8a5076cdb722499 Manifest.json"
  "a28165fcbc95b470e16a09fedea49f48f26c4dbc1d4d202c8b4c0ec1bf3f5caf Data/com.apple.CoreML/model.mlmodel"
  "516ea3e4badf5e72cb2447ab9fe5330c154365fbfd33c74acc6dad1fe35760f9 Data/com.apple.CoreML/weights/weight.bin"
)
SAM3_COREML_DETECT=(
  "1301c6d5c509a60dc6b8504c6528aac0b84d98992b116ddf78f8e853df90caab Manifest.json"
  "bd260b572ca1246d6c3885ec8437110921d27b95161acdb891f2dd7a28bc51f1 Data/com.apple.CoreML/model.mlmodel"
  "fff225129bf54d59030dacb7e42939e61903491679075bcf4c2a9e7e694864df Data/com.apple.CoreML/weights/weight.bin"
)

# SAM 3.1 as LiteRT files, for Android.
SAM_ANDROID_URL="${SAM_ANDROID_URL:-https://models.oscuru.com/sam31-android-v1}"
SAM_ANDROID=(
  "4ebf02514b25511245d49f3f88d3b6b8f8636ce4e84e7b76dfadeb64175ed0bd image0.tflite"
  "3f3fc724d1813482f9aea4f8722b8182455b2ff48064f089f15d1d4b1b6a2a15 image1.tflite"
  "9e0d1c5f3edc89ab70b8ba23f5f73e35eb5250c7da4076249cf84b763bee6f0f image2.tflite"
  "0d407e8f57a25aca1a6c6c7cba30b01ec9ec69faaf732e35f2f3ae1b2bd808f6 image3.tflite"
  "445fac2410683d5ac0f7bad7f16f69bf023bb15eff177f0eb42a6dfe81a15077 detect.tflite"
  "40b0434ee8bbbb26582964cd41d08d1686b3e4ff9263ea9ba25bf1076332a389 tap.tflite"
  "1c3e559929311a44ad038042141a55f67a2b73533d762e3e1425cb9478ea68ca prompts.bin"
  "bec48f70bd37bf8280a9d1ebf01642d26086f6122ba735baa08fe03c5a6e7448 SAM-LICENSE.txt"
)
if [[ "${1:-}" == "--android" ]]; then
  fetch_from "$ROOT/android/masks/src/main/assets/sam31" "$SAM_ANDROID_URL" "${SAM_ANDROID[@]}"
  echo "SAM 3.1 for Android: $ROOT/android/masks/src/main/assets/sam31"
  exit 0
fi

fetch "apple/coreml-depth-anything-v2-small" "cfef6f6f2a70783dedc0bfae40cecbc2052285d3" "${DEPTH[@]}"
echo "Model sources: $SOURCES"

if [[ "${ONNX_MODELS:-$([[ "$(uname -s)" == "Linux" ]] && echo 1 || echo 0)}" == "1" ]]; then
  ONNX="$SOURCES/onnx"
  fetch_into "$ONNX/BiRefNet-V2_lite-DIS5K" "ZhengPeng7/BiRefNet-V2_lite-DIS5K" "467ee245366e9c8d7c3bc0cfb0e2b47ce7c4a0bd" \
    "76ab71c2558d9cc77f53b63724edcd2bf7a42da8eeda48abc41b3332d42e8a52 onnx/model.onnx"
  fetch_into "$ONNX/rf-detr-seg-small-ONNX" "Younicorn/rf-detr-seg-small-ONNX" "c28f5b0f1fd33bc7781bea7b00efc0d1b4e8d961" \
    "b1eeb8087c84c0249befe815587bd0e08c51e2840839565a412bca8f2cd28066 onnx/model.onnx"
  fetch_into "$ONNX/sam2.1-hiera-small-ONNX" "onnx-community/sam2.1-hiera-small-ONNX" "e0218acf80c8609ba2c7e53ef9666927653193fa" \
    "aacf1f7137bb6fffcf6bf166abcfabe28f57a76059254f3fb611c4a64a208119 onnx/vision_encoder.onnx" \
    "260fd1f0a34e72a3dc79a739e563b4facc0ba75504818b433a1f808e66637456 onnx/vision_encoder.onnx_data" \
    "079c59b261f723ff5c6a125e69b0170a957b21c58738c28d2b0394ecd0587d7f onnx/prompt_encoder_mask_decoder.onnx" \
    "f9e59a584ab8ced21fa812c211bc01084204db1c9e92a5ef4fb3a49972b4e864 onnx/prompt_encoder_mask_decoder.onnx_data"
  fetch_into "$ONNX/skyseg" "JianyuanWang/skyseg" "3ba8c6df1d9ba9ff26f637c7ba9568ac11a9aa7f" \
    "ab9c34c64c3d821220a2886a4a06da4642ffa14d5b30e8d5339056a089aa1d39 skyseg.onnx"
  fetch_into "$ONNX/depth-anything-v2-small" "onnx-community/depth-anything-v2-small" "4472b7362082ad9968fee890ca0f1e5aca36b93d" \
    "afb6a5c28f3b6bf1618c6e43f02073ef9dfdc70e937502d51603e57b0a1df10c onnx/model.onnx"
  echo "ONNX models: $ONNX"
fi

if [[ -z "$SAM3_URL" || "${SAM3_MODELS:-1}" == "0" ]]; then
  echo "SAM 3.1: skipped"
elif [[ "$(uname -s)" == "Darwin" ]]; then
  fetch_from "$COMPILED/SAM3" "$SAM3_URL" "${SAM3_APP[@]}"
  # Left from builds that bundled every ONNX file.
  rm -f "$COMPILED"/SAM3/{image,detect}.onnx{,_data}
  # Compiled into ios/Models below, with the depth model.
  fetch_from "$SOURCES/SAM3ImagePass.mlpackage" "$SAM3_COREML_URL/SAM3ImagePass.mlpackage" "${SAM3_COREML[@]}"
  fetch_from "$SOURCES/SAM3DetectPass.mlpackage" "$SAM3_COREML_URL/SAM3DetectPass.mlpackage" "${SAM3_COREML_DETECT[@]}"
  echo "SAM 3.1: $COMPILED/SAM3"
else
  fetch_from "$SOURCES/onnx/sam3" "$SAM3_URL" "${SAM3[@]}"
  echo "SAM 3.1: $SOURCES/onnx/sam3"
fi

if [[ "$(uname -s)" == "Darwin" ]]; then
  mkdir -p "$COMPILED"
  for package in "$SOURCES"/*.mlpackage; do
    name="$(basename "$package" .mlpackage)"
    # Compiled once per checksum of its program and weights, so a changed model is compiled again
    # (a model converted differently can keep the very same weights).
    stamp="$COMPILED/$name.mlmodelc/.source"
    source="$(checksum "$package/Data/com.apple.CoreML/model.mlmodel") $(checksum "$package/Data/com.apple.CoreML/weights/weight.bin")"
    if [[ -f "$stamp" && "$(cat "$stamp")" == "$source" ]]; then continue; fi
    rm -rf "$COMPILED/$name.mlmodelc"
    xcrun coremlcompiler compile "$package" "$COMPILED" >/dev/null
    echo "$source" > "$stamp"
  done
  echo "Compiled models: $COMPILED"
fi
