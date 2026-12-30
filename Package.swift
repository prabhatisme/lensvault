// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LensVault",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "LensVaultCore", targets: ["LensVaultCore"]),
        .executable(name: "LensVaultApp", targets: ["LensVaultApp"]),
        .executable(name: "LensVaultMCP", targets: ["LensVaultMCP"])
    ],
    targets: [
        .target(
            name: "LensVaultCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Vision"),
                .linkedFramework("Photos"),
                .linkedFramework("CoreServices"),
                .linkedFramework("ImageIO"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Network"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "LensVaultApp",
            dependencies: ["LensVaultCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon")
            ]
        ),
        .executableTarget(
            name: "LensVaultMCP",
            dependencies: ["LensVaultCore"]
        ),
        .testTarget(
            name: "LensVaultCoreTests",
            dependencies: ["LensVaultCore"]
        )
    ],
    swiftLanguageModes: [.v5]
)
