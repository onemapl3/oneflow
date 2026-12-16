import Foundation

/// Poki's on-device pairing (Poki's RustPairing in native/ios-app/Poki/Runtime/RustLauncher.swift, and the sample's):
/// PokiLauncher listens and makes the PIN (`poki_pair_start`); this publishes the Bonjour service it describes, so
/// 设置 › 隐私与安全性 › 开发者模式 lists 「与 OneFlow 配对」. The record goes to `AppFiles.pairingFile`.
///
/// Events (Poki's launcher, as JSON): advertise, connected, pin, paired, failed. They arrive here on the main queue.
final class DevicePairing: NSObject, NetServiceDelegate {
    enum Event {
        case advertising
        case connected
        case pin(String)
        case paired(URL)
        case failed(String)
    }

    private var handle: OpaquePointer?
    private var box: Unmanaged<Box>?
    private var service: NetService?
    private var onEvent: ((Event) -> Void)?

    final class Box {
        let onEvent: ([String: Any]) -> Void
        init(_ onEvent: @escaping ([String: Any]) -> Void) { self.onEvent = onEvent }
    }

    /// Starts listening. `onEvent` runs on the main queue. False when the launcher did not start it.
    @discardableResult
    func start(hostName: String, saveTo: URL = AppFiles.pairingFile, identity: URL = AppFiles.pairingIdentity,
               onEvent: @escaping (Event) -> Void) -> Bool {
        cancel()
        self.onEvent = onEvent
        let config = ["host_name": hostName, "out_path": saveTo.path, "identity_path": identity.path]
        guard let body = try? JSONSerialization.data(withJSONObject: config) else { return false }
        let box = Unmanaged.passRetained(Box { [weak self] value in
            DispatchQueue.main.async { self?.received(value, saveTo: saveTo) }
        })
        let handle = String(decoding: body, as: UTF8.self).withCString {
            poki_pair_start($0, { context, text in
                guard let context, let text else { return }
                let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
                guard let value = (try? JSONSerialization.jsonObject(with: Data(String(cString: text).utf8))) as? [String: Any] else { return }
                box.onEvent(value)
            }, box.toOpaque())
        }
        guard let handle else {
            box.release()
            self.onEvent = nil
            return false
        }
        self.handle = handle
        self.box = box
        return true
    }

    func cancel() {
        if let handle { poki_pair_cancel(handle) }
        handle = nil
        // Released after the pairing task is gone: a late callback would still use it (as Poki does).
        if let box { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { box.release() } }
        box = nil
        unpublish()
        onEvent = nil
    }

    deinit { cancel() }

    private func received(_ value: [String: Any], saveTo: URL) {
        guard let event = value["event"] as? String else { return }
        switch event {
        case "advertise":
            publish(value)
            onEvent?(.advertising)
        case "connected":
            onEvent?(.connected)
        case "pin":
            onEvent?(.pin(value["pin"] as? String ?? ""))
        case "paired":
            unpublish()
            onEvent?(.paired(URL(fileURLWithPath: value["path"] as? String ?? saveTo.path)))
        case "failed":
            unpublish()
            onEvent?(.failed(value["detail"] as? String ?? "配对失败"))
        default:
            break
        }
    }

    private func publish(_ value: [String: Any]) {
        unpublish()
        guard let type = value["service_type"] as? String, let instance = value["instance"] as? String,
              let port = value["port"] as? Int else {
            onEvent?(.failed("配对广播缺少必要信息"))
            return
        }
        let service = NetService(domain: "local.", type: type.hasSuffix(".") ? type : type + ".", name: instance, port: Int32(port))
        if let txt = value["txt"] as? [String: Any] {
            service.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data(String(describing: $0).utf8) }))
        }
        service.delegate = self
        service.publish()
        self.service = service
    }

    private func unpublish() {
        service?.stop()
        service = nil
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? 0
        onEvent?(.failed("Bonjour 发布失败（\(code)）"))
    }
}
