// swift-tools-version: 6.2
// VideoLoaderKit – platform-neutral core of Video Loader: models, wire protocol, format parsing and selection,
// yt-dlp command lines and progress parsing. Used by the Mac app, the iOS app and the Share Extension.
import PackageDescription

let package = Package(
    name: "VideoLoaderKit",
    defaultLocalization: "de",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "VideoLoaderKit", targets: ["VideoLoaderKit"]),
    ],
    targets: [
        .target(name: "VideoLoaderKit"),
        .testTarget(
            name: "VideoLoaderKitTests",
            dependencies: ["VideoLoaderKit"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
