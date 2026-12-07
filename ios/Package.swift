// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "M3Player",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "M3Player", targets: ["M3Player"]),
    ],
    targets: [
        .target(name: "M3Player"),
    ]
)
