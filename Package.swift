// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "DriveCinemaCore",
    platforms: [.macOS(.v13), .iOS("18.0")],
    products: [.library(name: "DriveCinemaCore", targets: ["DriveCinemaCore"])],
    targets: [
        .target(name: "DriveCinemaCore", path: "maxuse/Core"),
        .testTarget(name: "DriveCinemaCoreTests", dependencies: ["DriveCinemaCore"], path: "Tests")
    ]
)
