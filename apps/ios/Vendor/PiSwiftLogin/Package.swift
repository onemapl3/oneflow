// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PiSwiftLogin",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "PiSwiftLogin", targets: ["PiSwiftLogin"])],
    targets: [.target(name: "PiSwiftLogin", resources: [.process("Resources")])]
)
