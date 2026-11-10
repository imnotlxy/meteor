// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "meteor_files",
    platforms: [
        .iOS("26.0")
    ],
    products: [
        .library(name: "meteor-files", targets: ["meteor_files"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        .package(name: "meteor_plugin_support", path: "../meteor_plugin_support")
    ],
    targets: [
        .target(
            name: "meteor_files",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "meteor-plugin-support", package: "meteor_plugin_support")
            ]
        )
    ]
)
