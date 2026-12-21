// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AListHelperIntegrated",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "AListHelper", targets: ["AListHelper"])],
    targets: [.executableTarget(name: "AListHelper", path: "Sources/AListHelper")]
)
