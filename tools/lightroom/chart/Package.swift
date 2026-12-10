// swift-tools-version: 6.2
import PackageDescription

// make-chart: a synthetic test chart as a linear raw DNG, written with Oscuru's own DNG code over
// one of your iPhone DNGs, so Lightroom and Oscuru see exactly the same input with the iPhone's
// colour matrices. See ../README.md.
let package = Package(
    name: "OscuruChart",
    platforms: [.macOS("27.0")],
    dependencies: [.package(path: "../../../ios/Packages/OscuruKit")],
    targets: [
        .executableTarget(name: "make-chart", dependencies: [.product(name: "OscuruCore", package: "OscuruKit")]),
    ],
    swiftLanguageModes: [.v6]
)
