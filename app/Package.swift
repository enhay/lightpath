// swift-tools-version: 6.0
import Foundation
import PackageDescription

let rustLibrary = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("../core/target/aarch64-apple-darwin/release/liblistary_core.a")
    .standardizedFileURL.path

let package = Package(
    name: "Listary",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "Listary", targets: ["Listary"])],
    targets: [
        .systemLibrary(name: "ListaryCoreFFI"),
        .target(
            name: "ListaryCore",
            dependencies: ["ListaryCoreFFI"],
            linkerSettings: [.unsafeFlags([rustLibrary])]
        ),
        .executableTarget(
            name: "Listary",
            dependencies: ["ListaryCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
            ]
        ),
    ]
)
