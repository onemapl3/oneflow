import SwiftUI

struct DraftBGMFlow: ViewModifier {
    @Binding var isPresented: Bool
    let pid: UUID
    let post: Post
    @EnvironmentObject private var store: Store
    @State private var session: VideoSession?
    /// The songs, then the part, each shown with the session it works on (a sheet shown by a flag read the session from
    /// before it was set, and came up empty).
    @State private var picking: Shown?
    @State private var trimming: Shown?
    /// The songs closed with one taken: its part comes next, so closing them does not end it.
    @State private var toTrim = false
    /// 发表为音乐图集 as the switch stands, and the 发布稿 it is for.
    @State private var album = false
    /// Where the 音乐图集's song stops (nil: its end).
    @State private var end: Double?
    @State private var draft: UUID?

    struct Shown: Identifiable {
        let id = UUID()
        let session: VideoSession
        /// 发表为音乐图集 and its end as the part's page opens with them.
        var album = false
        var end: Double?
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) { _, on in if on { open() } }
            .sheet(item: $picking, onDismiss: {
                if toTrim, let session {
                    toTrim = false
                    // After the list has slid away (as the music video's editor does it).
                    Task { try? await Task.sleep(for: .milliseconds(450)); trimming = Shown(session: session, album: album, end: end) }
                } else {
                    close()
                }
            }) { shown in
                SongPicker(session: shown.session) { used in
                    toTrim = used
                    picking = nil
                }
                .appEnv()
            }
            .fullScreenCover(item: $trimming, onDismiss: close) { shown in
                TrimView(session: shown.session, album: $album, albumEnd: $end, albumPhotos: AlbumPhotos(pid: pid, post: post),
                         albumNow: (shown.album, shown.end))
                    .appEnv()
            }
    }

    private func open() {
        guard let p = store.project(pid), let d = p.draft(of: post.id) else {
            isPresented = false
            return
        }
        let bgm = d.bgm ?? DraftBGM()
        let pid = pid, draft = d.id, store = store
        let s = VideoSession(edit: bgm.edit(for: post, in: p), source: VideoSource.of(post, in: p, signature: store.settings.signature),
                             locked: post.frozen == true) { e in
            store.updateDraft(pid, draft) { d in
                guard let song = e.song else {
                    d.bgm?.song = nil
                    d.bgm?.songID = nil
                    d.bgm?.start = nil
                    d.bgm?.search = nil
                    d.bgm?.recommend = nil
                    d.bgm?.album = nil
                    d.bgm?.end = nil
                    if d.bgm?.xhsPhotos == nil && d.bgm?.dyPhotos == nil { d.bgm = nil }
                    return
                }
                var b = d.bgm ?? DraftBGM()
                // Another song: the end picked on the last one is not this one's.
                if b.song != song || b.songID != e.songID { b.end = nil }
                b.song = song
                b.songID = e.songID
                b.start = e.songStart
                b.search = nil
                b.recommend = nil
                d.bgm = b
            }
        }
        album = bgm.album == true
        end = bgm.end
        self.draft = draft
        // Saved once it closes (and when the app goes to the background), not on every move of the song.
        s.hold(true)
        s.start()
        session = s
        if bgm.song == nil || s.songMissing { picking = Shown(session: s) } else { trimming = Shown(session: s, album: album, end: end) }
    }

    private func close() {
        guard picking == nil, trimming == nil, !toTrim else { return }
        session?.pause()
        session?.hold(false)
        // The switch with the song it is for, and the end picked: none without a song.
        if let draft, let d = store.project(pid)?.draft(of: post.id), d.id == draft {
            let on: Bool? = album && d.bgm?.song != nil ? true : nil
            let stop = d.bgm?.song != nil ? end : nil
            if d.bgm?.album != on || d.bgm?.end != stop {
                store.updateDraft(pid, draft) { d in
                    d.bgm?.album = on
                    d.bgm?.end = stop
                }
            }
        }
        session = nil
        draft = nil
        end = nil
        isPresented = false
    }
}

extension View {
    /// 配乐 of `post`'s 发布稿 while `isPresented`.
    func draftBGM(isPresented: Binding<Bool>, pid: UUID, post: Post) -> some View {
        modifier(DraftBGMFlow(isPresented: isPresented, pid: pid, post: post))
    }
}
