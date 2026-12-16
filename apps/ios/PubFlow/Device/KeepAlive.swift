import AVFoundation

/// Keeps OneFlow running in the background while 设置, WeChat or 小红书 is in front: silent audio mixed with whatever
/// else plays (UIBackgroundModes: audio), as Poki's KeepAlive does. Reference counted: pairing, the console and a run
/// can each hold it, and only the last `stop()` ends it.
@MainActor
final class KeepAlive {
    static let shared = KeepAlive()

    private var users = 0
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var interruption: NSObjectProtocol?

    var isOn: Bool { engine != nil }

    func start() {
        users += 1
        guard engine == nil else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            let format = engine.mainMixerNode.outputFormat(forBus: 0)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else {
                try? session.setActive(false, options: [.notifyOthersOnDeactivation])
                return
            }
            buffer.frameLength = buffer.frameCapacity   // zero-filled: silence
            engine.mainMixerNode.outputVolume = 0
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            self.engine = engine
            self.player = player
        } catch {
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            return
        }
        // Another app's audio can interrupt the session; play again when it ends.
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            MainActor.assumeIsolated {
                guard let self, let engine = self.engine else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
                if !engine.isRunning { try? engine.start(); self.player?.play() }
            }
        }
    }

    func stop() {
        users = max(0, users - 1)
        guard users == 0, let engine else { return }
        engine.stop()
        self.engine = nil
        player = nil
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        interruption = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
