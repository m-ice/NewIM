// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "newim_flutter",
    platforms: [.iOS(.v16)],
    products: [.library(name: "newim-flutter", targets: ["newim_flutter"])],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
    ],
    targets: [
        .binaryTarget(name: "NewIMNative", path: "Artifacts/NewIMNative.xcframework"),
        .target(name: "NewIMIOS", dependencies: ["NewIMNative"]),
        .target(
            name: "newim_flutter",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                "NewIMIOS",
            ]
        ),
    ]
)
