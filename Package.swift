// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "audcap",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "audcap", swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
