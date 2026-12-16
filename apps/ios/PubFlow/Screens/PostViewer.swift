import SwiftUI

struct PostViewer: View {
    let pid: UUID
    let postID: UUID
    @State private var page: Int
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var chrome = true
    @State private var adjusting: PhotoTarget?
    /// The photo showing is zoomed in: a drag pans it instead of paging or closing.
    @State private var zoomed = false
    /// Where a downward pull has taken the photos; far enough, it closes.
    @State private var pull: CGSize = .zero
    /// The drag under way is a pull down (true), or sideways (false, the pager's); nil until it has a direction.
    @State private var pulling: Bool?
    @State private var closing = false

    init(pid: UUID, postID: UUID, start: Int) {
        self.pid = pid
        self.postID = postID
        _page = State(initialValue: max(0, start))
    }

    private struct PhotoTarget: Identifiable {
        let id: String
    }

    var body: some View {
        let p = store.project(pid)
        let post = p?.post(postID)
        let items = post.map { po in po.ids.compactMap { p?.item($0) } } ?? []
        // 0 … 1 as the photos are pulled down: the black clears and the photo shrinks with it.
        let down = closing ? 1 : min(max(pull.height, 0) / 420, 1)
        let still = pull == .zero && !closing
        ZStack {
            Color.black.opacity(1 - down).ignoresSafeArea()
            TabView(selection: $page) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
                    ZoomPage(zoomed: $zoomed, onTap: { withAnimation(.easeOut(duration: 0.2)) { chrome.toggle() } }) {
                        if let post {
                            // As on the 发布稿: a Live Photo that goes out Live has its 实况 mark and plays.
                            LivePhotoPlayer(item: it, style: post.shownStyle(for: it.id, library: library), aspect: post.aspect, frame: i + 1,
                                            sends: post.keepsLive, tag: "viewer-live") {
                                RenderedPreview(item: it, style: post.shownStyle(for: it.id, library: library), frame: i + 1, width: 1600, aspect: post.aspect)
                            }
                        }
                    }
                    .tag(i)
                    .accessibilityIdentifier("viewer-page-\(i)")
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .scaleEffect(1 - down * 0.4)
            .offset(pull)
            .simultaneousGesture(pullToClose)
        }
        .overlay(alignment: .top) {
            if chrome, still {
                ZStack {
                    Text("\(min(page, max(items.count - 1, 0)) + 1) / \(items.count)")
                        .font(.subheadline.weight(.medium)).numbers()
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .glassBackground(in: .capsule)
                        .accessibilityIdentifier("viewer-counter")
                    HStack {
                        Button("关闭", systemImage: "xmark") { dismiss() }
                            .labelStyle(.iconOnly)
                            .glassButton()
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .accessibilityIdentifier("viewer-close")
                        Spacer()
                    }
                }
                .padding(.horizontal, 16)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if chrome, still, items.indices.contains(page), post?.isVideo == false, post?.frozen != true {
                Button("调整此张") { adjusting = PhotoTarget(id: items[page].id) }
                    .font(.body.weight(.semibold))
                    .glassButton()
                    .controlSize(.large)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                    .accessibilityIdentifier("viewer-adjust-photo")
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(!chrome)
        // See-through, so the post shows underneath while the photos are pulled down.
        .presentationBackground(.clear)
        .onChange(of: page) { _, _ in zoomed = false }
        .fullScreenCover(item: $adjusting) { t in StyleEditor(pid: pid, postID: postID, photo: t.id)
            .appEnv()
        }
    }

    /// Down from a photo at its full size pulls it away (as in Photos); sideways is the pager's.
    private var pullToClose: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { v in
                guard !zoomed else { return }
                let t = v.translation
                if pulling == nil { pulling = t.height > abs(t.width) }
                if pulling == true { pull = CGSize(width: t.width * 0.4, height: max(0, t.height)) }
            }
            .onEnded { v in
                let was = pulling
                pulling = nil
                guard was == true else { return }
                if v.translation.height > 110 || v.predictedEndTranslation.height > 280 {
                    withAnimation(.easeOut(duration: 0.2)) { closing = true }
                    dismiss()
                } else {
                    withAnimation(.spring(duration: 0.32, bounce: 0.15)) { pull = .zero }
                }
            }
    }
}

/// One page of the viewer: pinch (or double-tap) to zoom, drag to look around while zoomed; at full size the pager
/// keeps the swipes.
private struct ZoomPage<Content: View>: View {
    @Binding var zoomed: Bool
    let onTap: () -> Void
    @ViewBuilder let content: Content
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        content
            .scaleEffect(scale)
            .offset(offset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { v in
                        scale = min(max(lastScale * v.magnification, 1), 4)
                        zoomed = scale > 1
                    }
                    .onEnded { _ in
                        if scale < 1.05 { reset() } else { lastScale = scale }
                    })
            .highPriorityGesture(
                DragGesture()
                    .onChanged { v in
                        offset = CGSize(width: lastOffset.width + v.translation.width, height: lastOffset.height + v.translation.height)
                    }
                    .onEnded { _ in lastOffset = offset },
                including: scale > 1 ? .all : .subviews)
            .onTapGesture(count: 2) {
                withAnimation(.smooth(duration: 0.25)) {
                    if scale > 1 { reset() } else {
                        scale = 2.5
                        lastScale = 2.5
                        zoomed = true
                    }
                }
            }
            .onTapGesture { onTap() }
            // The page's own value, not handed down to what is on it (a Live Photo's mark says what it does itself).
            .accessibilityElement(children: .contain)
            .accessibilityValue(scale > 1 ? "放大" : "原大")
    }

    private func reset() {
        withAnimation(.smooth(duration: 0.25)) {
            scale = 1
            lastScale = 1
            offset = .zero
            lastOffset = .zero
        }
        zoomed = false
    }
}

struct StylePreviewFullScreen<Page: View>: View {
    let count: Int
    @Binding var page: Int
    let content: (Int) -> Page
    @Environment(\.dismiss) private var dismiss
    @State private var chrome = true
    @State private var zoomed = false

    init(count: Int, page: Binding<Int>, @ViewBuilder content: @escaping (Int) -> Page) {
        self.count = count
        _page = page
        self.content = content
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $page) {
                ForEach(0..<count, id: \.self) { i in
                    ZoomPage(zoomed: $zoomed, onTap: { withAnimation(.easeOut(duration: 0.2)) { chrome.toggle() } }) {
                        content(i)
                    }
                    .tag(i)
                    .accessibilityIdentifier("style-fullscreen-\(i)")
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
        }
        .overlay(alignment: .top) {
            if chrome {
                ZStack {
                    if count > 1 {
                        Text("\(min(page, max(count - 1, 0)) + 1) / \(count)")
                            .font(.subheadline.weight(.medium)).numbers()
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .glassBackground(in: .capsule)
                    }
                    HStack {
                        Button("关闭", systemImage: "xmark") { dismiss() }
                            .labelStyle(.iconOnly)
                            .glassButton()
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .accessibilityIdentifier("style-fullscreen-close")
                        Spacer()
                    }
                }
                .padding(.horizontal, 16)
                .transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(!chrome)
        .onChange(of: page) { _, _ in zoomed = false }
    }
}
