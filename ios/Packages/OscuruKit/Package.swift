// swift-tools-version: 6.2
import PackageDescription

// OscuruCore is pure Swift (Foundation only) and also builds and tests on Linux: the editing
// state, the colour pipeline's tables, statistics, saved filters, and the agent loop.
// OscuruGPU is the renderer on the graphics processor, through WebGPU (`CWebGPU`, wgpu-native:
// Metal on Apple's devices, Vulkan elsewhere); it builds and tests on Linux too, where Mesa's
// software Vulkan runs it. scripts/fetch-webgpu.sh fetches the library into Vendor/ first.
// OscuruRaw is pipeline stage 1 on the graphics processor: a raw file developed as OscuruCore's
// RawDeveloper (the CPU reference) defines it, for the renderer. RawTestFiles builds the small DNG
// files both are tested on.
// OscuruEngine (opening photos: raw files through OscuruRaw, other pictures through Apple's
// decoders; and the phone's models: Core Image, Vision, Core ML) and OscuruScripting
// (JavaScriptCore) exist only on Apple platforms.
let vendor = Context.packageDirectory + "/Vendor"

var products: [Product] = [
    .library(name: "OscuruCore", targets: ["OscuruCore"]),
    .library(name: "OscuruGPU", targets: ["OscuruGPU"]),
    .library(name: "OscuruRaw", targets: ["OscuruRaw"]),
]
var targets: [Target] = [
    .target(name: "OscuruCore"),
    .target(name: "RawTestFiles", dependencies: ["OscuruCore"], path: "Tests/RawTestFiles"),
    .testTarget(name: "OscuruCoreTests", dependencies: ["OscuruCore", "RawTestFiles"]),
    .target(name: "OscuruGPU", dependencies: ["OscuruCore", "CWebGPU"], resources: [.copy("Kernels")]),
    .testTarget(name: "OscuruGPUTests", dependencies: ["OscuruGPU"], resources: [.copy("pattern.wgsl")]),
    .target(name: "OscuruRaw", dependencies: ["OscuruCore", "OscuruGPU"], resources: [.copy("Kernels")]),
    .testTarget(name: "OscuruRawTests", dependencies: ["OscuruRaw", "RawTestFiles"]),
]

#if os(Linux)
targets.append(
    .target(
        name: "CWebGPU",
        linkerSettings: [
            .linkedLibrary("wgpu_native"),
            .unsafeFlags(["-L\(vendor)/linux", "-Xlinker", "-rpath", "-Xlinker", "\(vendor)/linux"]),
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
products.append(.library(name: "OscuruScripting", targets: ["OscuruScripting"]))
targets.append(.target(name: "OscuruEngine", dependencies: ["OscuruCore", "OscuruGPU", "OscuruRaw"], swiftSettings: [.swiftLanguageMode(.v5)]))
targets.append(.target(name: "OscuruScripting", dependencies: ["OscuruCore"], swiftSettings: [.swiftLanguageMode(.v5)]))
targets.append(.testTarget(name: "OscuruEngineTests", dependencies: ["OscuruEngine", "RawTestFiles"], swiftSettings: [.swiftLanguageMode(.v5)]))
targets.append(.testTarget(name: "OscuruScriptingTests", dependencies: ["OscuruScripting"], swiftSettings: [.swiftLanguageMode(.v5)]))
#endif

let package = Package(
    name: "OscuruKit",
    // The app's own: iOS 27 (and macOS 27 for the engine's tests). Written out, as Swift 6.2 has no .v27.
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v6]
)
