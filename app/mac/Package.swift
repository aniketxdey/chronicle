// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Chronicle",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Chronicle", targets: ["Chronicle"])],
    targets: [.executableTarget(name: "Chronicle", path: "Sources/Chronicle")]
)
