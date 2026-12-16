import Foundation

/// Where Poki's files live in OneFlow. Poki's NativeServicesWDA (Vendor/Poki/App, unchanged) reads
/// `AppFiles.pairingFile`, as it does in the Poki app (Poki/App/SetupState.swift).
enum AppFiles {
    /// Application Support/OneFlow/Device: what this device needs to drive itself (pairing record, pairing key).
    static var device: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("OneFlow", isDirectory: true).appendingPathComponent("Device", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The RPPairing record Poki's on-device pairing makes (iPadOS 27 takes only remote pairing over the loopback).
    static var pairingFile: URL { device.appendingPathComponent("pairing.plist") }

    /// The pairing host's own key (Poki's `identity_path`), kept so a second pairing is the same host.
    static var pairingIdentity: URL { device.appendingPathComponent("pairing-host.key") }

    /// The developer disk image (Poki's `ddi_dir`), downloaded once and mounted again after every restart (DiskImage).
    static var ddiDirectory: URL {
        let dir = device.appendingPathComponent("ddi", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
