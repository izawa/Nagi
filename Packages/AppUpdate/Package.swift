// swift-tools-version: 6.4
// AppUpdate: checking, verifying and swapping in a GitHub release of a Developer ID app, the way
// HanaLima does (DECISIONS D42). Knows nothing of Nagi: the app is a `Product`, so the same code can
// serve HanaLima and Kagitaba.
import PackageDescription

let package = Package(
    name: "AppUpdate",
    platforms: [.macOS(.v27)],
    products: [.library(name: "AppUpdate", targets: ["AppUpdate"])],
    targets: [
        .target(name: "AppUpdate"),
        .testTarget(name: "AppUpdateTests", dependencies: ["AppUpdate"]),
    ]
)
