# Oscuru on Android

The application's shared Swift running in an Android app: the screens of `OscuruFlow` (state and
actions), the assistant loop and QuickJS scripts, and the engine made of Oscuru's own RAW developer
and renderer (`OscuruRaw`, `OscuruGPU`, WebGPU on Vulkan). Kotlin only draws what the screens say,
with Compose and Material 3's stock components, and sends the actions the person takes, as the
iPhone's SwiftUI views do.

- `OscuruAndroid/`: the Swift package built into `liboscuru.so`. `AndroidApp` runs `AppModel` and
  answers the driver's JSON protocol (the command line's and the journeys'); `AndroidEngine` is a
  `PhotoEngine` on `RawSource` + `Renderer`; `CAndroidHost` is the JNI side, and drains Swift's
  main queue on Android's main looper, so the main actor is Android's main thread.
  `HostCalls` is what Swift asks of Kotlin and waits for: HTTP to Oscuru's server through Android's own
  client, Sign in with Google, Google Play purchases (`GoogleAccount.swift`).
- `app/`: the Android app (Kotlin, Compose), package `com.rudilosso.oscuru`. The system's document
  picker answers the application's photo requests, its share sheet shares, MediaStore saves to
  Pictures/Oscuru; Android decodes JPEG, HEIC, PNG and WebP and makes the JPEGs. `Host.kt` answers
  Swift's calls: `HttpURLConnection`, Credential Manager's Sign in with Google, Play Billing.

Who someone is on Android is their Google account, and credits are bought on Google Play, kept with
the Google account and separate from Apple IDs' (`server/README.md`, Android). Until the Google
side is set up (the OAuth clients, the Play products, the server's service account), signing in
says it isn't set up.

What is not there yet: the camera, masks found by models, depth, Settings, Italian.

## Building

```sh
WEBGPU_PLATFORMS="linux android" ./scripts/fetch-webgpu.sh
ANDROID_NDK_HOME=/path/to/android-ndk-r28c ./android/build-swift.sh x86_64 aarch64
(cd android && gradle assembleDebug -Poscuru.googleClientId=<web client ID>)   # Gradle 9.9, Android SDK platform 37.2
(cd android && gradle assembleDebug -Poscuru.fixtures=true)   # the journeys' fixtures and a played-back assistant (emulator, screenshots)
```

## Building

```sh
WEBGPU_PLATFORMS="linux android" ./scripts/fetch-webgpu.sh
ANDROID_NDK_HOME=/path/to/android-ndk-r28c ./android/build-swift.sh x86_64 aarch64
(cd android && gradle assembleDebug)          # Gradle 9.9, Android SDK platform 37.2
```

Swift 6.4.4 and its SDK for Android as the CI `android` job installs them. Headless on Linux
(Mesa's lavapipe for Vulkan): `swift run --package-path android/OscuruAndroid OscuruAndroidCheck photo.dng`.
