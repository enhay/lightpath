// swift-tools-version: 6.0
import Foundation
import PackageDescription

let rustLibrary = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("../core/target/aarch64-apple-darwin/release/liblightpath_core.a")
    .standardizedFileURL.path

let package = Package(
    name: "Lightpath",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "Lightpath", targets: ["Lightpath"])],
    targets: [
        .systemLibrary(name: "LightpathCoreFFI"),
        .target(
            name: "LightpathCore",
            dependencies: ["LightpathCoreFFI"],
            linkerSettings: [.unsafeFlags([rustLibrary])]
        ),
        .executableTarget(
            name: "Lightpath",
            dependencies: ["LightpathCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
            ]
        ),
    ]
)
