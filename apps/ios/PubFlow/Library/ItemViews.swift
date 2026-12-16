import Photos
import SwiftUI
import UIKit

/// Aspect-fill thumbnail of a project photo. The parent decides the frame (and so the crop).
struct ItemThumb: View {
    @EnvironmentObject private var library: PhotoLibrary
    let item: PItem
    var side: CGFloat = 400
    @State private var image: UIImage?
    /// Another device's photo in a cell with more pixels than its 360 px thumbnail: the sharp one, once it is here.
    @State private var sharp: UIImage?
    /// The cell's long side in pixels, rounded up to steps of 160 (another device's photos only).
    @State private var cellPx = 0
    @Environment(\.displayScale) private var displayScale

    private static let sharpOver = 440

    private var remote: Bool { RemoteMediaRegistry.shared.isRemote(item.id) }
    private var wantsSharp: Bool { cellPx > Self.sharpOver && remote }

    var body: some View {
        // In memory already: shown from the first frame, not after `task` comes back.
        let pic = sharp ?? (wantsSharp ? library.cachedSharpRemoteThumb(item, px: cellPx) : nil)
            ?? image ?? library.cachedThumb(item, side: side)
        Rectangle()
            .fill(PF.fill)
            .overlay {
                if let pic {
                    Image(uiImage: pic).resizable().scaledToFill().transition(.opacity)
                }
            }
            .clipped()
            .background {
                if remote {
                    GeometryReader { g in
                        Color.clear
                            .onAppear { cellPx = pixels(g.size) }
                            .onChange(of: g.size) { _, s in cellPx = pixels(s) }
                    }
                }
            }
            // The sharp one after the thumbnail, in line behind the photo open in the viewer, ahead of the project fill.
            .onChange(of: item.editKey) { _, _ in sharp = nil }
            .task(id: wantsSharp ? "\(item.id)|\(item.editKey)|\(cellPx)" : "") {
                guard wantsSharp else { return }
                if let img = await library.sharpRemoteThumb(item, px: cellPx), !Task.isCancelled {
                    sharp = img
                    #if DEBUG
                    fputs(String(format: "[grid-sharp] %.3f idx=%d px=%d\n", Date().timeIntervalSince1970,
                                 RemoteMediaRegistry.shared.entry(for: item.id)?.itemIndex ?? -1, cellPx), stderr)
                    #endif
                }
            }
            .task(id: "\(item.id)|\(item.editKey)|\(Int(side))") {
                if let hit = library.cachedThumb(item, side: side) {
                    image = hit
                    // If the hit came from a smaller bucket, still upgrade in background below.
                    let bucket = PhotoFiles.isFile(item.id) ? FileThumbDecoder.bucket(for: side) : Int(side)
                    let long = max(hit.cgImage?.width ?? Int(hit.size.width * hit.scale),
                                   hit.cgImage?.height ?? Int(hit.size.height * hit.scale))
                    if long >= min(bucket, 300) { return }
                }
                if PhotoFiles.isFile(item.id), !Edits.needsRender(item),
                   let quick = await library.fastFileThumb(item, side: side) {
                    guard !Task.isCancelled else { return }
                    image = quick.image
                    if quick.isFinal { return }
                }
                let img = await library.thumb(item, side: side)
                guard !Task.isCancelled, let img else { return }
                if image == nil {
                    withAnimation(.easeOut(duration: 0.14)) { image = img }
                } else {
                    image = img
                }
            }
    }

    private func pixels(_ s: CGSize) -> Int {
        let px = Int((max(s.width, s.height) * displayScale).rounded(.up))
        return (px + 159) / 160 * 160
    }
}

struct DragThumb: View {
    let item: PItem
    let library: PhotoLibrary
    var size: CGFloat = 64
    var side: CGFloat = 160

    var body: some View {
        ItemThumb(item: item, side: side)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .environmentObject(library)
    }
}

/// The whole photo, fitted, with its crop and rotation applied when it has been edited: the viewer's page.
/// Shown from its first frame with whatever is at hand (the whole picture read ahead, else its thumbnail, soft), and the
/// whole picture takes its place where it stands when it is in; another device's photo the same way, its preview kept on
/// this device so the next look is instant. Nothing is drawn over it while it comes: the viewer's corner spinner
/// (`waits`) says so once it takes a moment. Kept looking at another device's photo on a screen that has more pixels
/// than its preview, a sharper one comes in after a moment the same way.
struct FullItemImage: View {
    @EnvironmentObject private var library: PhotoLibrary
    let item: PItem
    var waits: ViewerWaits?
    /// The page on screen (not one beside it, read ahead): only it gets the sharper picture.
    var active = true
    @State private var image: UIImage?
    /// The thumbnail, read from disk when it was not in memory, until the whole picture is in.
    @State private var stand: UIImage?

    var body: some View {
        let whole = image ?? library.cachedViewerImage(item)
        let shown = whole ?? stand ?? library.cachedThumb(item, side: 360)
        Color.clear
            .aspectRatio(whole.map { $0.size.width / max($0.size.height, 1) } ?? item.ratio, contentMode: .fit)
            .overlay {
                if let shown { Image(uiImage: shown).resizable().scaledToFit() }
            }
            .task(id: "\(item.id)|\(item.editKey)") { await load() }
            .task(id: active ? "\(item.id)|\(item.editKey)|sharper" : "") {
                guard active, let s = await Self.sharper(item, library: library) else { return }
                image = s
            }
    }

    static func sharper(_ item: PItem, library: PhotoLibrary) async -> UIImage? {
        guard RemoteMediaRegistry.shared.isRemote(item.id), !item.isEdited, wantsSharper(item) else { return nil }
        // The preview first (here already, or the one in line), then a moment on it.
        guard await library.viewerImage(item) != nil, !Task.isCancelled else { return nil }
        try? await Task.sleep(for: .milliseconds(1500))
        guard !Task.isCancelled, let s = await library.sharperViewerImage(item), !Task.isCancelled else { return nil }
        return s
    }

    private func load() async {
        let id = item.id
        if let hit = library.cachedViewerImage(item) {
            image = hit
        } else {
            let waiting = waits?.after(id)
            defer { waiting?.cancel(); waits?.end(id) }
            let lib = library, it = item
            async let whole = lib.viewerImage(it)
            if lib.cachedThumb(it, side: 360) == nil, let t = await lib.thumb(it, side: 360), image == nil {
                stand = t
            }
            let img = await whole
            guard !Task.isCancelled else { return }
            if let img { image = img }
        }
    }

    /// Whether the photo fitted to this screen is larger than the 1600 preview, in pixels.
    static func wantsSharper(_ item: PItem) -> Bool {
        let screen = UIScreen.main.bounds.size
        let scale = UIScreen.main.scale
        let r = item.ratio
        let fit = r > screen.width / max(screen.height, 1)
            ? CGSize(width: screen.width, height: screen.width / r)
            : CGSize(width: screen.height * r, height: screen.height)
        return max(fit.width, fit.height) * scale > 1700
    }
}

/// The complete styled photo: in the style's 比例 (原比例: the card round the photo), or the shape a post picked.
struct RenderedPreview: View {
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var store: Store
    let item: PItem
    /// The collection or post style resolved for this asset.
    let style: FrameStyle
    /// Position in the collection or post, from 1 (the 135 edge print shows it).
    var frame: Int?
    var width: CGFloat = 540
    /// A post's own 比例; 原比例 (collections, and posts that keep it) draws what the style makes.
    var aspect: PostAspect = .original
    /// Fill the frame it is given (cropping), like the square cells of a 朋友圈 grid.
    var fill = false
    /// Told the picture's shape (width / height) each time it is drawn: at 原比例 a card's lines under the photo come
    /// from the photo's facts, so `shape(of:)` can only guess it before.
    var drawn: ((CGFloat) -> Void)?
    /// Until the picture is drawn, a small soft one drawn from the thumbnail (`PreviewCache.roughImage`), not an empty
    /// frame: for the one big preview of a page, not for grids (that would draw everything twice).
    var quick = false
    @State private var image: UIImage?
    @State private var rough: UIImage?

    private var canvas: CanvasSpec { CanvasSpec(aspect, style: style) }

    static func shape(of item: PItem, style: FrameStyle, aspect: PostAspect, frame: Int? = nil) -> CGFloat {
        let canvas = CanvasSpec(aspect, style: style)
        if let s = canvas.size { return s.width / s.height }
        let r = item.ratio
        var info = PhotoInfoCache.shared.cached(item.id) ?? PhotoInfo().merged(with: item)
        info.frame = frame ?? info.frame
        let photo = r >= 1 ? CGSize(width: 1000, height: 1000 / r) : CGSize(width: 1000 * r, height: 1000)
        let out = FrameRenderer.outputSize(photoSize: photo, style: style.positioned(for: MarkOrientation(ratio: r)), info: info, canvas: canvas)
        return out.width / max(out.height, 1)
    }

    static func renderLong(width: CGFloat, canvas: CanvasSpec, photoRatio: CGFloat) -> CGFloat {
        let ratio = canvas.size.map { $0.width / max($0.height, 1) } ?? photoRatio
        return min(width * 2, width / min(max(ratio, 0.01), 1)).rounded()
    }

    /// What is shown: the picture drawn for this view, else the same picture already in memory (drawn for this photo
    /// before), so the first frame has it instead of an empty frame until `task` comes back.
    private var shown: UIImage? {
        image ?? Self.inMemory(item: item, style: style, frame: frame, width: width, aspect: aspect, signature: store.settings.signature)
    }

    /// The picture a `RenderedPreview` of these makes, if it is in memory already (no drawing, no wait).
    @MainActor
    static func inMemory(item: PItem, style: FrameStyle, frame: Int?, width: CGFloat, aspect: PostAspect,
                         signature: SignatureSettings) -> UIImage? {
        let canvas = CanvasSpec(aspect, style: style)
        return PreviewCache.shared.cachedStyleImage(item: item, style: style, canvas: canvas, signature: signature,
                                                    long: renderLong(width: width, canvas: canvas, photoRatio: item.ratio), frame: frame)
    }

    private func displayRatio(_ image: UIImage?) -> CGFloat {
        if let s = canvas.size { return s.width / s.height }
        if let image { return image.size.width / max(1, image.size.height) }
        return item.ratio
    }

    private var key: Int {
        var h = Hasher()
        h.combine(item.id)
        h.combine(item.editKey)
        h.combine(style)
        h.combine(frame)
        h.combine(Int(width))
        h.combine(aspect)
        h.combine(store.settings.signature.cacheKey)
        return h.finalize()
    }

    var body: some View {
        let pic = shown
        let soft = pic == nil && quick ? (rough ?? PreviewCache.shared.cachedRough(item: item, style: style, aspect: aspect, frame: frame,
                                                                                    signature: store.settings.signature)) : nil
        Group {
            if fill {
                Rectangle().fill(PF.fill)
                    .overlay {
                        if let pic { Image(uiImage: pic).resizable().scaledToFill().transition(.opacity) }
                        else if let soft { Image(uiImage: soft).resizable().scaledToFill() }
                    }
                    .clipped()
            } else {
                Rectangle()
                    .fill(canvas.size == nil ? Color.clear : PF.fill)
                    .aspectRatio(displayRatio(pic ?? soft), contentMode: .fit)
                    .overlay {
                        if let pic { Image(uiImage: pic).resizable().scaledToFit().transition(.opacity) }
                        else if let soft { Image(uiImage: soft).resizable().scaledToFit() }
                    }
            }
        }
            .task(id: key) {
                guard quick, shown == nil else { return }
                let img = await PreviewCache.shared.roughImage(item: item, style: style, aspect: aspect, frame: frame,
                                                               signature: store.settings.signature, library: library)
                guard !Task.isCancelled else { return }
                rough = img
            }
            .task(id: key) {
                let shape = canvas
                let long = Self.renderLong(width: width, canvas: shape, photoRatio: item.ratio)
                let img = await PreviewCache.shared.styleImage(item: item, style: style, canvas: shape, signature: store.settings.signature,
                                                               long: long, frame: frame, library: library)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { image = img }
                if let img { drawn?(img.size.width / max(img.size.height, 1)) }
            }
    }
}
