// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HarnessLight",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "HarnessLight", targets: ["HarnessLight"]),
        .library(name: "HarnessLightCore", targets: ["HarnessLightCore"]),
    ],
    targets: [
        .target(name: "HarnessLightCore"),
        .executableTarget(name: "HarnessLight", dependencies: ["HarnessLightCore"]),
        .executableTarget(name: "SelfTest", dependencies: ["HarnessLightCore"]),
    ]
)
