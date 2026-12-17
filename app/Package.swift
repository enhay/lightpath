// swift-tools-version: 6.0
import Foundation
import PackageDescription

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rustLibrary = root.appendingPathComponent("../core/target/aarch64-apple-darwin/release/liblightpath_core.a").standardizedFileURL.path
let privateSearch = FileManager.default.fileExists(atPath: root.appendingPathComponent("AI").path)

var targets: [Target] = [
    .systemLibrary(name: "LightpathCoreFFI"),
    .target(name: "LightpathCore", dependencies: ["LightpathCoreFFI"], linkerSettings: [.unsafeFlags([rustLibrary]), .linkedLibrary("archive"), .linkedLibrary("xml2")]),
    .target(
        name: "LightpathKit",
        dependencies: ["LightpathCore"],
        path: "Sources/Lightpath",
        resources: [.process("Resources")],
        linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ApplicationServices"),
                         .linkedFramework("Carbon"), .linkedFramework("Security")]
    ),
    .executableTarget(
        name: "Lightpath",
        dependencies: [.target(name: "LightpathKit")] + (privateSearch ? [.target(name: "LightpathAI")] : []),
        path: "Sources/LessFinder",
        swiftSettings: privateSearch ? [.define("PRIVATE_SEARCH")] : []
    ),
    .testTarget(name: "LightpathTests", dependencies: ["LightpathKit"]),
]
if privateSearch {
    targets += [
        .target(name: "LightpathAI", dependencies: ["LightpathKit", "LightpathCore", .product(name: "OpenAI", package: "OpenAI")],
                path: "AI/Sources/LightpathAI", resources: [.process("Resources")]),
        .testTarget(name: "LightpathAITests", dependencies: ["LightpathAI", "LightpathKit"], path: "AI/Tests/LightpathAITests"),
    ]
}
let package = Package(
    name: "Lightpath",
    defaultLocalization: "en",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "LessFinder", targets: ["Lightpath"])],
    dependencies: privateSearch ? [.package(url: "https://github.com/MacPaw/OpenAI", exact: "0.6.0")] : [],
    targets: targets
)
