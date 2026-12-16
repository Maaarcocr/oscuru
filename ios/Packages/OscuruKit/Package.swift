// swift-tools-version: 6.2
import PackageDescription

// OscuruCore is pure Swift (Foundation only) and also builds and tests on Linux: the editing
// state, the colour pipeline's tables, statistics, saved filters, and the agent loop.
// OscuruGPU is the renderer on the graphics processor, through WebGPU (`CWebGPU`, wgpu-native:
// Metal on Apple's devices, Vulkan elsewhere); it builds and tests on Linux too, where Mesa's
// software Vulkan runs it. scripts/fetch-webgpu.sh fetches both dependencies first.
// OscuruRaw is pipeline stage 1 on the graphics processor: a raw file developed as OscuruCore's
// RawDeveloper (the CPU reference) defines it, for the renderer. RawTestFiles builds the small DNG
// files both are tested on.
// LibRaw unpacks native sensor sites. Oscuru handles demosaic, including the X-Trans tile.
// OscuruScripting uses the same QuickJS-ng interpreter on every platform.
// OscuruEngine (ImageIO, Vision, Core ML and the remaining camera fallback) is Apple-only.
let vendor = Context.packageDirectory + "/Vendor"

var products: [Product] = [
    .library(name: "OscuruCore", targets: ["OscuruCore"]),
    .library(name: "OscuruScripting", targets: ["OscuruScripting"]),
    .library(name: "OscuruGPU", targets: ["OscuruGPU"]),
    .library(name: "OscuruRaw", targets: ["OscuruRaw"]),
    .library(name: "OscuruFlow", targets: ["OscuruFlow"]),
    .library(name: "OscuruFixtures", targets: ["OscuruFixtures"]),
    .executable(name: "oscuru-cli", targets: ["OscuruCLI"]),
]
var targets: [Target] = [
    .target(name: "OscuruCore", resources: [.copy("CameraResponses.plist"), .copy("CameraLibrary.bin")]),
    .target(name: "CQuickJS", cSettings: [.define("QUICKJS_NG_BUILD"), .define("_GNU_SOURCE")], linkerSettings: [.linkedLibrary("m")]),
    .target(name: "OscuruScripting", dependencies: ["OscuruCore", "CQuickJS"]),
    .testTarget(name: "OscuruScriptingTests", dependencies: ["OscuruScripting"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .target(name: "RawTestFiles", dependencies: ["OscuruCore"], path: "Tests/RawTestFiles"),
    .testTarget(name: "OscuruCoreTests", dependencies: ["OscuruCore", "RawTestFiles"]),
    .target(name: "OscuruGPU", dependencies: ["OscuruCore", "CWebGPU"], resources: [.copy("Kernels")]),
    .testTarget(name: "OscuruGPUTests", dependencies: ["OscuruGPU"], resources: [.copy("pattern.wgsl")]),
    .target(name: "CUnpack", cxxSettings: [.headerSearchPath("LibRaw")], linkerSettings: [.linkedLibrary("z")]),
    .target(name: "OscuruRaw", dependencies: ["OscuruCore", "OscuruGPU", "CUnpack"], resources: [.copy("Kernels")]),
    .testTarget(name: "OscuruRawTests", dependencies: ["OscuruRaw", "RawTestFiles", "CUnpack"]),
    // The application without its screens: every screen's state and actions, the services the
    // platform provides behind protocols, and the driver the command line and journeys use.
    .target(name: "OscuruFlow", dependencies: ["OscuruCore", "OscuruScripting"], swiftSettings: [.swiftLanguageMode(.v5)]),
    // Hosts that are not a phone: an engine that draws nothing, Oscuru's server, the App Store,
    // the camera and a model all played back, for the command line, the journeys and UI tests.
    .target(name: "OscuruFixtures", dependencies: ["OscuruFlow"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .executableTarget(name: "OscuruCLI", dependencies: ["OscuruFlow", "OscuruFixtures"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .testTarget(name: "OscuruFlowTests", dependencies: ["OscuruFlow", "OscuruFixtures"], swiftSettings: [.swiftLanguageMode(.v5)]),
]

// `#if` here is the machine building, not the one built for: a Linux machine also cross-builds
// for Android (Swift's Android SDK), so the library is chosen per platform built for.
#if os(Linux)
targets.append(
    .target(
        name: "CWebGPU",
        linkerSettings: [
            .linkedLibrary("wgpu_native"),
            .unsafeFlags(["-L\(vendor)/linux", "-Xlinker", "-rpath", "-Xlinker", "\(vendor)/linux"], .when(platforms: [.linux])),
            .unsafeFlags(["-L\(vendor)/android-aarch64"], .when(platforms: [.android])),
        ]))
#else
targets.append(.binaryTarget(name: "WGPUNative", path: "Vendor/WGPUNative.xcframework"))
targets.append(
    .target(
        name: "CWebGPU", dependencies: ["WGPUNative"],
        linkerSettings: [
            .linkedFramework("Metal"), .linkedFramework("QuartzCore"), .linkedFramework("CoreGraphics"), .linkedFramework("Foundation"),
            .linkedLibrary("objc"),
        ]))
products.append(.library(name: "OscuruEngine", targets: ["OscuruEngine"]))
targets.append(.target(name: "OscuruEngine", dependencies: ["OscuruCore", "OscuruGPU", "OscuruRaw"], swiftSettings: [.swiftLanguageMode(.v5)]))
targets.append(.testTarget(name: "OscuruEngineTests", dependencies: ["OscuruEngine", "RawTestFiles"], swiftSettings: [.swiftLanguageMode(.v5)]))
#endif

let package = Package(
    name: "OscuruKit",
    // The app's own: iOS 27 (and macOS 27 for the engine's tests). Written out, as Swift 6.2 has no .v27.
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v6],
    cxxLanguageStandard: .cxx17
)
