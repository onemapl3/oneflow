import PhotosUI
import SwiftUI
import UIKit

struct MarkThumb: View {
    let item: PItem
    let style: FrameStyle
    let canvas: CanvasSpec
    let frame: Int
    /// The signature to draw (the editor's, with the name being typed); nil: the app's.
    var signature: SignatureSettings?
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var store: Store
    @State private var image: UIImage?

    private var key: Int {
        var h = Hasher()
        h.combine(item.id)
        h.combine(item.editKey)
        h.combine(style)
        h.combine(canvas)
        h.combine(frame)
        h.combine((signature ?? store.settings.signature).cacheKey)
        return h.finalize()
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                PF.fill
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .task(id: key) {
            let img = await PreviewCache.shared.markThumb(item: item, style: style, canvas: canvas, signature: signature ?? store.settings.signature,
                                                         frame: frame, library: library)
            if Task.isCancelled { return }
            if let img { image = img }
        }
    }
}

extension PreviewCache {
    /// A watermark tile: the style drawn on the photo, cropped round the watermark (4:3); with no watermark, the
    /// middle of the picture.
    func markThumb(item: PItem, style: FrameStyle, canvas: CanvasSpec, signature: SignatureSettings, frame: Int,
                   library: PhotoLibrary) async -> UIImage? {
        guard let photo = await stylePhoto(item, library: library) else { return nil }
        var facts = await PhotoInfoCache.shared.info(for: item, library: library)
        facts.frame = frame
        let target = canvas.scaled(toLong: 900)
        let key = "m|\(item.id)|\(item.editKey)|\(style.hashValue)|\(target.id)|\(facts.hashValue)|\(signature.cacheKey)"
        if let hit = cached(key) { return hit }
        let st = style, sig = signature, fx = facts
        let img = await Task.detached(priority: .utility) { () -> UIImage in
            MarkThumbCrop.crop(FrameRenderer.renderWithReport(photo: photo, style: st, info: fx, canvas: target, signature: sig))
        }.value
        keep(img, key)
        return img
    }
}

enum MarkThumbCrop {
    /// Width ÷ height of a tile.
    static let aspect: CGFloat = 4.0 / 3.0

    static func crop(_ r: FrameRenderer.Result) -> UIImage {
        let size = r.image.size
        var w: CGFloat, h: CGFloat
        var center: CGPoint
        if let m = r.signatureRect, m.width > 0 {
            // Room round the mark, but not so little that the photo under it is lost.
            w = max(m.width * 1.45, m.height * 2.6 * aspect, min(size.width, size.height) * 0.4)
            center = CGPoint(x: m.midX, y: m.midY)
        } else {
            w = size.width
            center = CGPoint(x: size.width / 2, y: size.height / 2)
        }
        h = w / aspect
        if h > size.height { h = size.height; w = h * aspect }
        if w > size.width { w = size.width; h = w / aspect }
        var box = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
        box.origin.x = min(max(0, box.minX), size.width - w)
        box.origin.y = min(max(0, box.minY), size.height - h)
        guard let cg = r.image.cgImage?.cropping(to: box.integral) else { return r.image }
        return UIImage(cgImage: cg)
    }
}

/// Imports a picture picked in Photos as a watermark file (MarkStore), for 我的水印.
enum MarkImport {
    static func load(_ item: PhotosPickerItem) async -> String? {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
        return await Task.detached(priority: .userInitiated) { MarkStore.save(data) }.value
    }
}
