// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ApexCore",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "ApexCore", targets: ["ApexCore"]),
        .library(name: "ApexBluetooth", targets: ["ApexBluetooth"])
    ],
    targets: [
        .target(name: "ApexCore"),
        // The Bluetooth link on CoreBluetooth; it holds nothing on a system that has no CoreBluetooth.
        .target(name: "ApexBluetooth", dependencies: ["ApexCore"]),
        .testTarget(name: "ApexCoreTests", dependencies: ["ApexCore", "ApexBluetooth"], resources: [.copy("Resources")])
    ]
)
