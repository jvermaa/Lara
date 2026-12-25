// swift-tools-version: 6.0
import PackageDescription

// One library per workstream so parallel work never touches the same directory.
// Each depends only on VectorCore; VectorKit wires them together.
let workstreams = ["VectorModel", "VectorScreen", "VectorActions", "VectorApps", "VectorSafety",
                   "VectorVoice", "VectorBrowser", "VectorGrounding", "VectorOverlay"]
let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

var targets: [Target] = [
    .target(name: "VectorCore", swiftSettings: v5),
    .testTarget(name: "VectorCoreTests", dependencies: ["VectorCore"], swiftSettings: v5),
    // VectorOverlay is only the menu bar app's HUD and pointer, so VectorKit does not link it.
    .target(name: "VectorKit",
            dependencies: ["VectorCore"] + workstreams.filter { $0 != "VectorOverlay" }.map { Target.Dependency(stringLiteral: $0) },
            swiftSettings: v5),
    .testTarget(name: "VectorKitTests", dependencies: ["VectorKit", "VectorHarness"], swiftSettings: v5),
    // Exit-test suites, sim and fixtures: for the command-line tool and tests, never linked into the app.
    .target(name: "VectorHarness", dependencies: ["VectorKit", "VectorCore", "VectorApps", "VectorModel", "VectorSafety"],
            swiftSettings: v5),
    .executableTarget(name: "vector", dependencies: ["VectorKit", "VectorHarness", "VectorCore", "VectorModel"],
                      swiftSettings: v5),
    .executableTarget(name: "VectorApp", dependencies: ["VectorKit", "VectorCore", "VectorOverlay", "VectorVoice",
                                                        "VectorActions", "VectorScreen", "VectorModel"],
                      swiftSettings: v5),
]
for w in workstreams {
    let extra: [Target.Dependency] = w == "VectorVoice" ? [.product(name: "FluidAudio", package: "FluidAudio")] : []
    targets.append(.target(name: w, dependencies: ["VectorCore"] + extra, swiftSettings: v5))
    targets.append(.testTarget(name: w + "Tests", dependencies: [.target(name: w), "VectorCore"], swiftSettings: v5))
}

let package = Package(
    name: "Vector",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "VectorKit", targets: ["VectorKit"]),
        .executable(name: "vector", targets: ["vector"]),
        .executable(name: "VectorApp", targets: ["VectorApp"]),
    ],
    dependencies: [.package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.7")],
    targets: targets
)
