// swift-tools-version: 6.0
import Foundation
import PackageDescription

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rustLibrary = root.appendingPathComponent("../core/target/aarch64-apple-darwin/release/liblightpath_core.a").standardizedFileURL.path
let hasConversation = FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/LightpathAI/Orchestration/AISearchSession.swift").path)
// Only the distribution tree links Sparkle. A local build without a feed key stays offline.
let hasUpdates = hasConversation && FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/LightpathAI/Orchestration/OfficialPrompts.swift").path)
var dependencies: [Package.Dependency] = []
if hasConversation { dependencies.append(.package(url: "https://github.com/MacPaw/OpenAI", exact: "0.6.0")) }
if hasUpdates { dependencies.append(.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")) }

var targets: [Target] = [
    .systemLibrary(name: "LightpathCoreFFI"),
    .target(name: "LightpathCore", dependencies: ["LightpathCoreFFI"], linkerSettings: [.unsafeFlags([rustLibrary]), .linkedLibrary("archive"), .linkedLibrary("xml2")]),
    .target(
        name: "LightpathKit",
        dependencies: [.target(name: "LightpathCore")] + (hasUpdates ? [.product(name: "Sparkle", package: "Sparkle")] : []),
        path: "Sources/Lightpath",
        resources: [.process("Resources")],
        swiftSettings: hasUpdates ? [.define("SPARKLE_UPDATES")] : [],
        linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ApplicationServices"),
                         .linkedFramework("Carbon"), .linkedFramework("Security")]
    ),
    .executableTarget(
        name: "Lightpath",
        dependencies: [.target(name: "LightpathKit")] + (hasConversation ? [.target(name: "LightpathAI")] : []),
        path: "Sources/LessFinder",
        swiftSettings: hasConversation ? [.define("AI_SEARCH")] : [],
        linkerSettings: hasUpdates ? [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])] : []
    ),
    .testTarget(name: "LightpathTests", dependencies: ["LightpathKit"]),
]
if hasConversation {
    targets += [
        .target(name: "LightpathAI", dependencies: ["LightpathKit", "LightpathCore", .product(name: "OpenAI", package: "OpenAI")],
                path: "Sources/LightpathAI", resources: [.process("Resources")]),
    ]
    if FileManager.default.fileExists(atPath: root.appendingPathComponent("AI/Tests/LightpathAITests").path) {
        targets.append(
            .testTarget(name: "LightpathAITests", dependencies: ["LightpathAI", "LightpathKit"], path: "AI/Tests/LightpathAITests")
        )
    }
}
let package = Package(
    name: "Lightpath",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "LessFinder", targets: ["Lightpath"])],
    dependencies: dependencies,
    targets: targets
)
