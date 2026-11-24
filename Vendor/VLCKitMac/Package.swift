// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "DriveCinemaVLCMac",
    platforms: [.macOS("15.0")],
    products: [.library(name: "VLCKit", targets: ["VLCKit"])],
    targets: [.binaryTarget(name: "VLCKit", path: "VLCKit.xcframework")]
)
