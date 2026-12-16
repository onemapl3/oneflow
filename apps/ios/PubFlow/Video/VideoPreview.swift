import AVFoundation
import SwiftUI
import UIKit

/// Plays a finished video on a loop, 9:16. Tap the picture to pause or play, the speaker to mute or unmute.
struct VideoPreview: View {
    let url: URL
    @StateObject private var loop = LoopPlayer()

    var body: some View {
        let _ = hangMark("preview body")
        PlayerLayerView(player: loop.player)
            .aspectRatio(9 / 16, contentMode: .fit)
            .background(Color.black)
            .contentShape(Rectangle())
            .onTapGesture { loop.togglePause() }
            .overlay {
                if loop.paused {
                    Image(systemName: "play.fill")
                        .font(.title)
                        .foregroundStyle(.white)
                        .padding(18)
                        .background(.black.opacity(0.45), in: Circle())
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Button { loop.muted.toggle() } label: {
                    Image(systemName: loop.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .padding(8)
                        .background(.black.opacity(0.45), in: Circle())
                        .padding(10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loop.muted ? "取消静音" : "静音")
                .accessibilityIdentifier("video-mute")
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(loop.paused ? "播放" : "暂停")
            .onAppear { loop.play(url) }
            .onChange(of: url) { _, u in loop.play(u) }
            .onDisappear { loop.stop() }
    }
}

@MainActor
final class LoopPlayer: ObservableObject {
    let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var current: URL?
    @Published var muted = false {
        didSet { player.isMuted = muted || SimQuiet.muteOutput }
    }
    /// Paused by a tap on the picture.
    @Published private(set) var paused = false

    func togglePause() {
        if paused { player.play() } else { player.pause() }
        paused.toggle()
    }

    func play(_ url: URL) {
        if current != url {
            current = url
            player.removeAllItems()
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        }
        // Sound even with the ring switch on silent, without stopping other apps for good.
        if !SimQuiet.on { try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers]) }
        player.isMuted = muted || SimQuiet.muteOutput
        player.play()
        paused = false
    }

    func stop() {
        player.pause()
    }
}

private struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class View: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> View {
        hangMark("player view")
        let v = View()
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        v.backgroundColor = .black
        return v
    }

    func updateUIView(_ v: View, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }
}
