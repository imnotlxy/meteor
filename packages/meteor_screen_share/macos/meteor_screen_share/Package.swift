// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "meteor_screen_share",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .library(name: "meteor-screen-share", targets: ["meteor_screen_share"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        // Resolved by the Flutter tool to the flutter_webrtc plugin package,
        // whose WebRTC product is the one copy of the framework in the app.
        .package(name: "flutter_webrtc", path: "../flutter_webrtc")
    ],
    targets: [
        .target(
            name: "meteor_screen_share",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "flutter-webrtc", package: "flutter_webrtc"),
                .product(name: "WebRTC", package: "flutter_webrtc")
            ]
        )
    ]
)
