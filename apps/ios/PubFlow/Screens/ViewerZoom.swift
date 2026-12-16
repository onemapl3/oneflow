import SwiftUI
import UIKit


/// The zoom of the photo on screen in the viewer: whether it is zoomed (paging and pull-to-close wait while it is),
/// whether two fingers are on it, and ⌘+ ⌘− ⌘0 for it. The page on screen hands in its scroll view.
@MainActor
final class ViewerZoom: ObservableObject {
    @Published private(set) var zoomed = false
    /// Two fingers pinching the photo on screen. Not drawn: the viewer's drag reads it and leaves a pinch alone.
    private(set) var pinching = false
    private weak var view: ZoomScrollView?

    func attach(_ v: ZoomScrollView) {
        guard view !== v else { return }
        view = v
        pinching = false
        let z = v.isZoomed
        DispatchQueue.main.async { [weak self] in self?.set(z) }
    }

    func report(_ v: ZoomScrollView, zoomed z: Bool) {
        guard view === v else { return }
        set(z)
    }

    func report(_ v: ZoomScrollView, pinching p: Bool) {
        guard view === v else { return }
        pinching = p
    }

    func zoomIn() { view?.step(by: 1.6) }
    func zoomOut() { view?.step(by: 1 / 1.6) }
    func fit() { view?.fit(animated: true) }

    private func set(_ z: Bool) {
        if zoomed != z { zoomed = z }
    }
}

/// One photo of the viewer: fitted to the page and zoomed as above. Zoomed in, the photo is read again larger so it
/// stays sharp. Another device's photo on a screen with more pixels than its preview gets a sharper one after a moment,
/// as `FullItemImage` does.
struct ZoomPhoto: View {
    let item: PItem
    let active: Bool
    @ObservedObject var zoom: ViewerZoom
    /// The viewer's corner spinner, told while the whole photo is still coming (nothing is drawn over the photo).
    var waits: ViewerWaits?
    let onTap: () -> Void
    let onPinchAway: () -> Void
    @EnvironmentObject private var library: PhotoLibrary
    @State private var image: UIImage?
    @State private var sharp: UIImage?
    @State private var wantsSharp = false

    /// The long edge a zoomed photo is read at: the Mac's window is larger; a phone keeps less in memory.
    private static let zoomedLong: CGFloat = Dev.isMac ? 6000 : 4096

    var body: some View {
        // From the first frame: the whole picture read ahead, else the thumbnail (soft) until it is in.
        let shown = sharp ?? image ?? library.cachedViewerImage(item) ?? library.cachedThumb(item, side: 360)
        ZoomPhotoView(image: shown, ratio: item.ratio, active: active, zoom: zoom,
                      onTap: onTap, onPinchAway: onPinchAway, onZoomedIn: { if !wantsSharp { wantsSharp = true } })
            .accessibilityElement()
            .accessibilityLabel("照片")
            .accessibilityValue(active && zoom.zoomed ? "放大" : "原大")
            .accessibilityIdentifier(active ? "viewer-zoom" : "viewer-zoom-page")
            .task(id: "\(item.id)|\(item.editKey)") {
                sharp = nil
                wantsSharp = false
                let id = item.id
                if let hit = library.cachedViewerImage(item) {
                    image = hit
                } else {
                    let waiting = waits?.after(id)
                    defer { waiting?.cancel(); waits?.end(id) }
                    let lib = library, it = item
                    async let whole = lib.viewerImage(it)
                    if image == nil, lib.cachedThumb(it, side: 360) == nil, let t = await lib.thumb(it, side: 360), image == nil {
                        image = t
                    }
                    if let img = await whole, !Task.isCancelled { image = img }
                }
            }
            .task(id: active ? "\(item.id)|\(item.editKey)|sharper" : "") {
                guard active, let s = await FullItemImage.sharper(item, library: library) else { return }
                image = s
            }
            .task(id: wantsSharp && active) {
                guard wantsSharp && active, sharp == nil else { return }
                let full = await Self.picture(item, library: library, long: Self.zoomedLong)
                guard !Task.isCancelled else { return }
                sharp = full
            }
            .onChange(of: active) { _, on in
                // Paged away: the full-size picture goes (it is large); the page comes back fitted.
                if !on { sharp = nil; wantsSharp = false }
            }
    }

    /// The photo with its crop and colour, at most `long` on the long edge (as `FullItemImage` reads it).
    static func picture(_ item: PItem, library: PhotoLibrary, long: CGFloat) async -> UIImage? {
        if item.isEdited, let src = await PhotoSource.load(id: item.id, library: library, maxPixel: Int(long * 1.1)) {
            let it = item
            return await Task.detached(priority: .userInitiated) { Edits.render(src, item: it, outLong: long) }.value
        }
        return await library.large(item.id, maxSide: long)
    }
}

private struct ZoomPhotoView: UIViewRepresentable {
    let image: UIImage?
    let ratio: CGFloat
    let active: Bool
    let zoom: ViewerZoom
    let onTap: () -> Void
    let onPinchAway: () -> Void
    let onZoomedIn: () -> Void

    func makeUIView(context: Context) -> ZoomScrollView { ZoomScrollView() }

    func updateUIView(_ v: ZoomScrollView, context: Context) {
        v.onTap = onTap
        v.onPinchAway = onPinchAway
        v.onZoomedIn = onZoomedIn
        v.onZoom = { [weak zoom, weak v] z in
            guard let zoom, let v else { return }
            zoom.report(v, zoomed: z)
        }
        v.onPinch = { [weak zoom, weak v] on in
            guard let zoom, let v else { return }
            zoom.report(v, pinching: on)
        }
        v.show(image, ratio: ratio)
        if active {
            zoom.attach(v)
        } else if v.isZoomed {
            v.fit(animated: false)
        }
    }
}

/// The scroll view that zooms a photo (UIKit's: the pinch, the double tap and the zoomed drag work as in Photos, and on
/// the Mac the trackpad's pinch and two-finger scroll as in any Mac app). Fitted, it does not scroll, so a swipe is the
/// row's and a drag down or up the viewer's.
final class ZoomScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var ratio: CGFloat = 1
    private var laidOut: CGSize = .zero
    private var pinchFromFit = false
    var onTap: (() -> Void)?
    var onPinchAway: (() -> Void)?
    var onZoomedIn: (() -> Void)?
    var onZoom: ((Bool) -> Void)?
    /// Two fingers came down on the photo (true) and lifted (false).
    var onPinch: ((Bool) -> Void)?

    var isZoomed: Bool { zoomScale > minimumZoomScale + 0.01 }

    init() {
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 8
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = Dev.isMac ? .fast : .normal
        backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = false
        imageView.accessibilityIgnoresInvertColors = true
        addSubview(imageView)
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        addGestureRecognizer(double)
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped))
        single.require(toFail: double)
        addGestureRecognizer(single)
        pinchGestureRecognizer?.addTarget(self, action: #selector(pinched(_:)))
        #if targetEnvironment(macCatalyst)
        // On the Mac a scroll view moves with two fingers, not with the button held down; zoomed, a drag moves the
        // photo too (as in Photos). A finger on a screen moves it as it is.
        held.allowedScrollTypesMask = []
        held.maximumNumberOfTouches = 1
        addGestureRecognizer(held)
        #endif
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if targetEnvironment(macCatalyst)
    private lazy var held = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === held { return isZoomed }
        return super.gestureRecognizerShouldBegin(g)
    }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        let most = CGPoint(x: max(contentSize.width - bounds.width, 0), y: max(contentSize.height - bounds.height, 0))
        contentOffset = CGPoint(x: min(max(contentOffset.x - t.x, 0), most.x),
                                y: min(max(contentOffset.y - t.y, 0), most.y))
    }
    #endif

    /// A sharper picture of the same photo keeps the zoom; another shape starts again fitted.
    func show(_ image: UIImage?, ratio r: CGFloat) {
        let shape = image.map { $0.size.width / max($0.size.height, 1) } ?? r
        if imageView.image !== image { imageView.image = image }
        if abs(shape - ratio) > 0.01 {
            ratio = shape
            laidOut = .zero
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != laidOut, bounds.width > 0, bounds.height > 0 {
            laidOut = bounds.size
            zoomScale = 1
            let fit = ratio > bounds.width / bounds.height
                ? CGSize(width: bounds.width, height: bounds.width / ratio)
                : CGSize(width: bounds.height * ratio, height: bounds.height)
            imageView.frame = CGRect(origin: .zero, size: fit)
            contentSize = fit
        }
        center()
    }

    /// The photo in the middle while it is smaller than the page.
    private func center() {
        let dx = max((bounds.width - contentSize.width) / 2, 0)
        let dy = max((bounds.height - contentSize.height) / 2, 0)
        imageView.center = CGPoint(x: contentSize.width / 2 + dx, y: contentSize.height / 2 + dy)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        center()
        onZoom?(isZoomed)
        if zoomScale > 1.3 { onZoomedIn?() }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        // Let go just over the fitted size: back on it, not a hair zoomed (which would hold the row and the pull-down).
        if scale > minimumZoomScale + 0.001, scale < 1.15 { fit(animated: true) }
    }

    func fit(animated: Bool) {
        setZoomScale(minimumZoomScale, animated: animated)
    }

    /// ⌘+ and ⌘−: about the middle of what shows.
    func step(by f: CGFloat) {
        let to = min(max(zoomScale * f, minimumZoomScale), maximumZoomScale)
        guard abs(to - zoomScale) > 0.001 else { return }
        let mid = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: imageView)
        zoom(around: mid, to: to)
    }

    private func zoom(around p: CGPoint, to scale: CGFloat) {
        let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
        zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height), animated: true)
    }

    @objc private func tapped() { onTap?() }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        if isZoomed { fit(animated: true) } else { zoom(around: g.location(in: imageView), to: 2.5) }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchFromFit = !isZoomed
            onPinch?(true)
        case .ended:
            onPinch?(false)
            if pinchFromFit && zoomScale < 0.75 { onPinchAway?() }
        case .cancelled, .failed:
            onPinch?(false)
        default: break
        }
    }
}

/// What shows over the viewer's photo only while it is not zoomed (原图).
struct WhileFitted<Content: View>: View {
    @ObservedObject var zoom: ViewerZoom
    @ViewBuilder let content: Content
    var body: some View {
        if !zoom.zoomed { content }
    }
}
