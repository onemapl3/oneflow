import AVFoundation
import SwiftUI

struct MusicVideoCard: View {
    let pid: UUID
    let post: Post
    let project: Project
    @EnvironmentObject private var store: Store
    @State private var session: VideoSession?
    @State private var editing = false
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var toaster: Toaster

    /// 复制一份再改 (the editor of a 发布稿 that went out): another version, opened.
    private func copy() {
        guard let id = store.duplicatePost(pid, post.id), let made = store.project(pid)?.post(id) else { return }
        editing = false
        router.open(pid, post: made)
        toaster.show("已创建副本")
    }

    private var source: VideoSource { VideoSource.of(post, in: project, signature: store.settings.signature) }

    var body: some View {
        VStack(spacing: 12) {
            if let session {
                MusicVideoCardRow(session: session, frozen: post.frozen == true) {
                    session.pause()
                    editing = true
                }
            } else {
                MusicVideoCardRow.stage(VideoEdit.of(post).aspect.ratio) {
                    Color.black.opacity(0.08)
                }
            }
        }
        .onAppear {
            if session == nil {
                let pid = pid, id = post.id, store = store
                let s = VideoSession(edit: VideoEdit.of(post), source: source, locked: post.frozen == true) { e in
                    store.updatePost(pid, id) { $0.videoEdit = e }
                    MusicStore.setChoiceName(e.song, for: id)
                }
                session = s
                s.start()
            }
        }
        // The draft's photos, their order or their styles changed elsewhere (选图, 样式).
        .onChange(of: source.key) { _, _ in session?.update(source: source) }
        // Back from the Photos app (a photo edited there): the preview catches up, as the export would.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            session?.checkPhotos()
        }
        .onDisappear { session?.pause() }
        .fullScreenCover(isPresented: $editing) {
            Group {
                if let session {
                    MusicVideoEditor(session: session, owner: post.draftID ?? post.id, pid: pid, cid: post.cid,
                                     onCopy: post.frozen == true ? copy : nil)
                }
            }
            .appEnv()
        }
    }

}

struct MusicVideoCardRow: View {
    @ObservedObject var session: VideoSession
    let frozen: Bool
    let edit: () -> Void

    static var maxHeight: CGFloat { (UIScreen.main.bounds.height * 0.72).rounded() }

    @ViewBuilder
    static func stage<Content: View>(_ ratio: Double, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .aspectRatio(ratio, contentMode: .fit)
            .overlay { Rectangle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5).allowsHitTesting(false) }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: maxHeight)
            .background(Color(.secondarySystemBackground))
    }

    var body: some View {
        Self.stage(session.edit.aspect.ratio) {
            MusicVideoPreview(session: session, rounded: false)
        }
        HStack(spacing: 10) {
            // The song, the length and the 画幅 open the editor too (the first place one taps to change the song).
            Button(action: edit) {
                HStack(spacing: 10) {
                    Label(session.songTitle, systemImage: session.edit.song == nil ? "speaker.slash" : "music.note")
                        .font(.subheadline)
                        .foregroundStyle(session.songMissing ? Color.orange : Color.primary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(VideoClock.text(session.timeline.total) + " · " + session.edit.aspect.title)
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("video-song")
            Button(frozen ? "查看" : "编辑视频", action: edit)
                .glassProminentButton()
                .accessibilityIdentifier("video-edit")
        }
        .padding(.horizontal, 16)
    }
}

/// The live preview in the video's 画幅, tap to play or pause.
struct MusicVideoPreview: View {
    @ObservedObject var session: VideoSession
    /// The big ▶ over the picture when paused; the editor has its own and keeps the picture clear.
    var showsPlay = true
    /// Round corners (the editor); the 发布稿 shows it edge to edge, as it does the photos.
    var rounded = true
    /// A pinch and a drag on a photo in the editor (取景), shown on the picture until let go.
    var liveScale: CGFloat = 1
    var liveOffset: CGSize = .zero

    var body: some View {
        VideoPlayerLayer(player: session.player)
            .overlay {
                if let still = session.still { Image(decorative: still, scale: 1).resizable().allowsHitTesting(false) }
            }
            .scaleEffect(liveScale)
            .offset(liveOffset)
            .aspectRatio(session.edit.aspect.ratio, contentMode: .fit)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: rounded ? 6 : 0, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { session.togglePlay() }
            .overlay {
                if session.timeline.clips.isEmpty && !session.preparing {
                    Text("暂无可用照片").font(.footnote).foregroundStyle(.white)
                } else if !session.playing && showsPlay {
                    Image(systemName: "play.fill")
                        .font(.title)
                        .foregroundStyle(.white)
                        .padding(18)
                        .background(.black.opacity(0.45), in: Circle())
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if session.preparing {
                    Label("正在准备照片", systemImage: "hourglass")
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.5), in: Capsule())
                        .padding(10)
                } else if !session.missing.isEmpty {
                    Text("\(session.missing.count) 张照片暂无法读取（可能尚未从 iCloud 下载）")
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.5), in: Capsule())
                        .padding(10)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(session.playing ? "暂停" : "播放")
            .accessibilityIdentifier("video-preview")
    }
}

struct VideoPlayerLayer: UIViewRepresentable {
    let player: AVPlayer

    final class View: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> View {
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

enum VideoClock {
    /// 0:27.0
    static func text(_ t: Double) -> String {
        let t = (max(0, t) * 10).rounded() / 10
        let m = Int(t) / 60
        return String(format: "%d:%04.1f", m, t - Double(m * 60))
    }

    /// 0:42 (whole seconds), for where a part of a song starts and ends.
    static func minute(_ t: Double) -> String {
        let s = Int(max(0, t).rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// 1.5 秒
    static func seconds(_ s: Double) -> String {
        let r = (s * 10).rounded() / 10
        return (r == r.rounded() ? String(format: "%.0f", r) : String(format: "%.1f", r)) + " 秒"
    }
}
