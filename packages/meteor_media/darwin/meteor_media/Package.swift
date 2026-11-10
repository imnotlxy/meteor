// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "meteor_media",
    platforms: [
        .iOS("26.0"),
        .macOS("26.0")
    ],
    products: [
        .library(name: "meteor-media", targets: ["meteor_media"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        .package(name: "meteor_plugin_support", path: "../meteor_plugin_support")
    ],
    targets: [
        .target(
            name: "meteor_media",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "meteor-plugin-support", package: "meteor_plugin_support")
            ]
        )
    ]
)
