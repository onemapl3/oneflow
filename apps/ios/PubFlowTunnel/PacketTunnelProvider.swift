import NetworkExtension
import PokiLoopback

final class PacketTunnelProvider: NEPacketTunnelProvider {
    /// Posted (a Darwin notification, no payload) as the tunnel stops for a reason that is not a failure: turned off in
    /// 设置, or another VPN took the single packet tunnel. Named after this extension's bundle id (Poki's TunnelStopSignal).
    static let stoppedOnPurposeSuffix = ".stopped-on-purpose"

    private let packets = DispatchQueue(label: "oneflow.loopback.packets")
    private var running = false

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        setTunnelNetworkSettings(LoopbackNetworkSettings.make()) { error in
            self.packets.async {
                if error == nil { self.running = true; self.readPackets() }
                completionHandler(error)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        if TunnelStop.isOnPurpose(reason), let id = Bundle.main.bundleIdentifier {
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 CFNotificationName((id + Self.stoppedOnPurposeSuffix) as CFString), nil, nil, true)
        }
        packets.async { self.running = false; completionHandler() }
    }

    private func readPackets() {
        guard running else { return }
        packetFlow.readPackets { packets, protocols in
            self.packets.async {
                guard self.running else { return }
                var reflected: [Data] = []
                for (packet, family) in zip(packets, protocols) where family.int32Value == AF_INET {
                    if let packet = LoopbackPacket.reflect(packet) { reflected.append(packet) }
                }
                if !reflected.isEmpty {
                    guard self.packetFlow.writePackets(reflected, withProtocols: Array(repeating: NSNumber(value: AF_INET), count: reflected.count)) else {
                        self.running = false
                        self.cancelTunnelWithError(NSError(domain: "OneFlowLoopback", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "本机回环不再接收数据，请在 OneFlow 中重新开启。"]))
                        return
                    }
                }
                self.readPackets()
            }
        }
    }
}
