// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ReserveGauge",
    platforms: [
        .macOS(.v13)
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1")
    ],
    targets: [
        .executableTarget(
            name: "ReserveGauge",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/ReserveGauge",
            resources: [
                .copy("Scripts/reservegauge-claude-statusline-bridge.py"),
                .copy("Scripts/reservegauge-activity.py"),
                .copy("Scripts/reservegauge-codex-notify.py"),
                .copy("Resources/ProviderMarks")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
