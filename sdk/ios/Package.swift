// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "NewIMIOS",
    platforms: [.iOS(.v16)],
    products: [.library(name: "NewIMIOS", targets: ["NewIMIOS"])],
    targets: [
        .binaryTarget(name: "NewIMNative", path: "Artifacts/NewIMNative.xcframework"),
        .target(name: "NewIMIOS", dependencies: ["NewIMNative"]),
        .testTarget(name: "NewIMIOSTests", dependencies: ["NewIMIOS"]),
    ]
)
