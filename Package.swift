// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "Bookmarker",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "Bookmarker", targets: ["Bookmarker"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        .target(name: "BookmarkerCore"),
        .executableTarget(
            name: "Bookmarker",
            dependencies: ["BookmarkerCore", .product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "BookmarkerCoreTests", dependencies: ["BookmarkerCore"]),
        .testTarget(name: "BookmarkerAppTests", dependencies: ["Bookmarker"]),
    ],
    swiftLanguageModes: [.v5]
)
