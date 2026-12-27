// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Unmask",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Unmask", targets: ["Unmask"])
    ],
    targets: [
        .executableTarget(
            name: "Unmask",
            path: "Sources/Unmask"
        )
    ]
)
