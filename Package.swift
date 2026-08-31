// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "DWMB",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CPcap", path: "Sources/CPcap"),
        .target(name: "DWMBCore", dependencies: ["CPcap"]),
        .executableTarget(
            name: "DWMBApp",
            dependencies: ["DWMBCore"],
            resources: [.copy("Resources")]
        ),
        .testTarget(name: "DWMBCoreTests", dependencies: ["DWMBCore"]),
    ]
)
