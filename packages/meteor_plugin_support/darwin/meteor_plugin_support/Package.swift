// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "meteor_plugin_support",
    platforms: [
        .iOS("15.0"),
        .macOS("12.0")
    ],
    products: [
        .library(name: "meteor-plugin-support", targets: ["meteor_plugin_support"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "meteor_plugin_support",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ]
        )
    ]
)
