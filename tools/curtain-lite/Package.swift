// swift-tools-version: 6.0
import PackageDescription

// Curtain Lite: only the Keep Awake curtain of ThreeFingerSwitcher, with no multitouch dependency,
// so it builds with the Command Line Tools on Intel and Apple-silicon Macs alike.
let package = Package(
    name: "CurtainLite",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "CurtainLite",
            path: "Sources/CurtainLite",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
