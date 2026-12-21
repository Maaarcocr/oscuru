// swift-tools-version: 6.2
import PackageDescription

// Oscuru's shared Swift as one library an Android app loads (`liboscuru.so`): the application's
// screens (OscuruFlow) driven over a JSON channel, on an engine made of the platform-free renderer
// and RAW developer (OscuruGPU, OscuruRaw: WebGPU on Vulkan). Built with Swift's SDK for Android:
//
//     swift build --swift-sdk x86_64-unknown-linux-android28 -c release      (the emulator)
//     swift build --swift-sdk aarch64-unknown-linux-android28 -c release     (phones)
//
// android/build-swift.sh builds it and copies it, with Swift's runtime, into the app.
// On Linux, `swift run OscuruAndroidCheck <file.dng>` runs the same engine and flow headless.
let package = Package(
    name: "OscuruAndroid",
    products: [
        .library(name: "oscuru", type: .dynamic, targets: ["OscuruAndroid"])
    ],
    dependencies: [.package(path: "../../ios/Packages/OscuruKit")],
    targets: [
        // The JNI side: calls from Kotlin, answers back to it, the main queue on Android's main looper.
        .target(
            name: "CAndroidHost",
            linkerSettings: [.linkedLibrary("android", .when(platforms: [.android])), .linkedLibrary("log", .when(platforms: [.android]))]),
        .target(
            name: "OscuruAndroid",
            dependencies: [
                "CAndroidHost",
                .product(name: "OscuruCore", package: "OscuruKit"),
                .product(name: "OscuruGPU", package: "OscuruKit"),
                .product(name: "OscuruRaw", package: "OscuruKit"),
                .product(name: "OscuruScripting", package: "OscuruKit"),
                .product(name: "OscuruFlow", package: "OscuruKit"),
                .product(name: "OscuruFixtures", package: "OscuruKit"),
                // SAM3Finder, its models run by LiteRT (LiteRTMasks); ONNX Runtime is never loaded.
                .product(name: "OscuruONNX", package: "OscuruKit"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "OscuruAndroidCheck", dependencies: ["OscuruAndroid"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
