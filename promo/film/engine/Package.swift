// swift-tools-version: 6.2
import PackageDescription

// The film's edit, developed by the app's own engine: `promo-render` opens a photo in OscuruKit's
// Engine, runs the assistant's scripts on it in the app's ScriptRuntime, one step after another,
// and writes the photo as opened and after each step, at full size. macOS only, as the engine is.
let package = Package(
    name: "PromoRender",
    platforms: [.macOS("27.0")],
    dependencies: [.package(path: "../../../ios/Packages/OscuruKit")],
    targets: [
        .executableTarget(
            name: "promo-render",
            dependencies: [
                .product(name: "OscuruCore", package: "OscuruKit"),
                .product(name: "OscuruEngine", package: "OscuruKit"),
                .product(name: "OscuruScripting", package: "OscuruKit"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
