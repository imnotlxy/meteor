// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "meteor_files",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "meteor-files", targets: ["meteor_files"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "meteor_files",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ]
        )
    ]
)
