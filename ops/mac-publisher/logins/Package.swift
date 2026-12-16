// swift-tools-version: 6.2
// oneflow-logins: finds the web logins already on this Mac (OneFlow's own browser profiles, the old publisher's
// ego lite, Chrome and the other browsers SweetCookieKit reads) and copies one into an account's OneFlow profile.
// A command-line tool because SweetCookieKit is macOS-only (`#if os(macOS)` is false under Mac Catalyst); the
// Mac app ships this binary next to agent-browser and starts it with posix_spawn.
import PackageDescription

let package = Package(
    name: "oneflow-logins",
    platforms: [.macOS(.v13)],
    dependencies: [
        // MIT, steipete. Pinned: reads Chromium/Safari/Firefox cookies, asks the Keychain only after a domain match.
        .package(url: "https://github.com/steipete/SweetCookieKit.git", revision: "10d08f07a24621cb3534a227d501685e29705c2a"),
    ],
    targets: [
        .executableTarget(
            name: "oneflow-logins",
            dependencies: [.product(name: "SweetCookieKit", package: "SweetCookieKit")],
            linkerSettings: [.linkedLibrary("sqlite3")]),
    ])
