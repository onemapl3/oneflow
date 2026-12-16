// swift-tools-version: 5.10
// PokiCore: the MCP server that runs on the phone. No UIKit or SwiftUI, so it builds and tests on Linux;
// what only iOS has (the keychain, ImageIO, the runner launcher) comes in through CoreHost.
import PackageDescription

let package = Package(
    name: "PokiCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "PokiCore", targets: ["PokiCore"])],
    targets: [
        .target(name: "PokiCore"),
        // OneFlow: Poki's test target (PokiCoreTests) and its simulator check (poki-sim-check) are left out, with
        // their folders (apps/ios/Vendor/Poki/NOTICE.md).
    ]
)
