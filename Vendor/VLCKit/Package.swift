// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DriveCinemaVLC",
    platforms: [.iOS("18.0")],
    products: [.library(name: "MobileVLCKit", targets: ["MobileVLCKit"])],
    targets: [.binaryTarget(name: "MobileVLCKit", path: "MobileVLCKit.xcframework")]
)
