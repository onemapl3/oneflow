import SwiftUI

/// Draw the latest slider or drag sample as soon as the previous frame finishes.
struct LiveMarkPreview: View {
    let item: PItem
    /// The style as this photo goes out (what the photo sets its own way already on it).
    let style: FrameStyle
    let canvas: CanvasSpec
    let frame: Int
    let adjusting: Bool
    let signature: SignatureSettings
    /// The mark can be dragged (not on a photo that keeps a position of its own, in the shared editor).
    var draggable = true
    let onOrientation: (MarkOrientation) -> Void
    /// Where the mark was dragged to, for the editor to keep on the post or on this photo.
    let onMove: (MarkPlacement, MarkOrientation) -> Void
    let turnPage: (Int) -> Void
    @EnvironmentObject private var library: PhotoLibrary
    @State private var rendered: FrameRenderer.Result?
    @State private var dragOrigin: CGPoint?
    @State private var updates: AsyncStream<Request>.Continuation?

    private struct Request: Equatable {
        let style: FrameStyle
        let canvas: CanvasSpec
        let signature: SignatureSettings
    }

    private var request: Request {
        Request(style: style, canvas: canvas.scaled(toLong: adjusting || dragOrigin != nil ? 680 : 1400), signature: signature)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 20).onEnded { value in
                        let delta = value.translation
                        if abs(delta.width) > max(30, abs(delta.height)) { turnPage(delta.width < 0 ? 1 : -1) }
                    })
                if let rendered {
                    let scale = min(geo.size.width / rendered.size.width, geo.size.height / rendered.size.height)
                    let size = CGSize(width: rendered.size.width * scale, height: rendered.size.height * scale)
                    Image(uiImage: rendered.image).resizable().frame(width: size.width, height: size.height)
                        .allowsHitTesting(false)
                    if draggable, let rect = rendered.signatureRect, style.sign || style.template == .signature {
                        let hit = rect.applying(CGAffineTransform(scaleX: scale, y: scale))
                        RoundedRectangle(cornerRadius: 3)
                            .strokeBorder(.white.opacity(adjusting || dragOrigin != nil ? 0.65 : 0), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            .frame(width: max(4, hit.width + 4), height: max(4, hit.height + 4))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                            .accessibilityElement().accessibilityLabel("拖动水印").accessibilityIdentifier("mark-drag")
                            // The mark's own size in points: the handle is never under 44, which hides a small mark growing.
                            .accessibilityValue("\(Int(hit.width.rounded()))×\(Int(hit.height.rounded()))")
                            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("mark-preview"))
                                .onChanged { value in
                                    let origin = dragOrigin ?? CGPoint(x: hit.midX / size.width, y: hit.midY / size.height)
                                    dragOrigin = origin
                                    let center = CGPoint(
                                        x: min(max(hit.width / (2 * size.width), origin.x + value.translation.width / size.width), 1 - hit.width / (2 * size.width)),
                                        y: min(max(hit.height / (2 * size.height), origin.y + value.translation.height / size.height), 1 - hit.height / (2 * size.height)))
                                    onMove(MarkPlacement(place: .center, center: center), rendered.orientation)
                                }
                                .onEnded { _ in dragOrigin = nil })
                            .position(x: (geo.size.width - size.width) / 2 + hit.midX, y: (geo.size.height - size.height) / 2 + hit.midY)
                    }
                } else {
                    ProgressView()
                }
            }
            .coordinateSpace(name: "mark-preview")
        }
        .onChange(of: request) { _, value in updates?.yield(value) }
        .task {
            let (stream, continuation) = AsyncStream<Request>.makeStream(bufferingPolicy: .bufferingNewest(1))
            updates = continuation
            continuation.yield(request)
            defer { continuation.finish() }
            guard let photo = await PreviewCache.shared.stylePhoto(item, library: library) else { return }
            guard !Task.isCancelled else { return }
            onOrientation(MarkOrientation(ratio: CGFloat(photo.width) / CGFloat(photo.height)))
            var info = await PhotoInfoCache.shared.info(for: item, library: library)
            info.frame = frame
            let facts = info
            for await value in stream {
                if Task.isCancelled { break }
                let result = await Task.detached(priority: .userInitiated) {
                    FrameRenderer.renderWithReport(photo: photo, style: value.style, info: facts, canvas: value.canvas, signature: value.signature)
                }.value
                if Task.isCancelled { break }
                rendered = result
            }
        }
    }
}
