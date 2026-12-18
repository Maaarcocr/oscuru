# Oscuru on Android (proof of life)

The application's shared Swift running in an Android app: the screens of `OscuruFlow` (state and
actions), the assistant loop and QuickJS scripts, and the engine made of Oscuru's own RAW developer
and renderer (`OscuruRaw`, `OscuruGPU`, WebGPU on Vulkan). Kotlin only draws what the screens say,
with Compose and Material 3's stock components, and sends the actions the person takes, as the
iPhone's SwiftUI views do.

- `OscuruAndroid/`: the Swift package built into `liboscuru.so`. `AndroidApp` runs `AppModel` and
  answers the driver's JSON protocol (the command line's and the journeys'); `AndroidEngine` is a
  `PhotoEngine` on `RawSource` + `Renderer`; `CAndroidHost` is the JNI side, and drains Swift's
  main queue on Android's main looper, so the main actor is Android's main thread.
- `app/`: the Android app (Kotlin, Compose). The system's document picker answers the
  application's photo requests; Android's own encoder makes its JPEGs.

What is not there yet: Oscuru's server, purchases and the model are the journeys' fixtures (the
played-back assistant), since Android has no sign-in or purchases of its own yet; RAW files only
(no JPEG/HEIC decoding handed in); no camera, masks found by models, depth, Save or Share.

## Building

```sh
WEBGPU_PLATFORMS="linux android" ./scripts/fetch-webgpu.sh
ANDROID_NDK_HOME=/path/to/android-ndk-r28c ./android/build-swift.sh x86_64 aarch64
(cd android && gradle assembleDebug)          # Gradle 9.9, Android SDK platform 37.2
```

Swift 6.4.4 and its SDK for Android as the CI `android` job installs them. Headless on Linux
(Mesa's lavapipe for Vulkan): `swift run --package-path android/OscuruAndroid OscuruAndroidCheck photo.dng`.
