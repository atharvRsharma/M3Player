// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "M3Player",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "M3Player", targets: ["M3Player"]),
    ],
    dependencies: [.package(url: "https://github.com/sbooth/CXXTagLib.git", exact: "2.3.2")],
    targets: [
        .target(name: "MediaTags", dependencies: [.product(name: "taglib", package: "CXXTagLib")]),
        // xtool uses the binary target name to locate, embed and sign the framework.
        .binaryTarget(name: "MobileVLCKit",
                      url: "https://github.com/useanytv/vlckit-spm/releases/download/3.7.4/VLCKit-all.xcframework.zip",
                      checksum: "64ee816c5380baac1ceb596462a209139d6da57686eb59f46dc9c32b8cb5728f"),
        .target(name: "M3Player", dependencies: [
            "MediaTags",
            .target(name: "MobileVLCKit", condition: .when(platforms: [.iOS]))
        ], linkerSettings: [
            .linkedFramework("QuartzCore"), .linkedFramework("CoreText"), .linkedFramework("AVFoundation"),
            .linkedFramework("Security"), .linkedFramework("CFNetwork"), .linkedFramework("AudioToolbox"),
            .linkedFramework("OpenGLES", .when(platforms: [.iOS])), .linkedFramework("CoreGraphics"),
            .linkedFramework("VideoToolbox"), .linkedFramework("CoreMedia"),
            .linkedLibrary("c++"), .linkedLibrary("xml2"), .linkedLibrary("z"),
            .linkedLibrary("bz2"), .linkedLibrary("iconv")
        ]),
    ],
    cxxLanguageStandard: .cxx17
)
