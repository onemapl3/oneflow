import SwiftUI
import UIKit


/// What a grid's swipe picks from and how: a grid gives one while photos are being picked, nil otherwise.
struct SwipePick {
    /// How many photos the grid shows, and each one's id, in the grid's order.
    var count: Int
    var id: (Int) -> String
    /// Picked now, in the order picked; `set` takes the new list as the finger moves.
    var picked: [String]
    var set: ([String]) -> Void
    /// Passed over but never picked by a swipe (a video where a post takes photos, a photo the collection has already).
    var skips: (Int) -> Bool = { _ in false }
    /// At most this many picked: a swipe stops there, and `full` is said once.
    var limit = Int.max
    var full: () -> Void = {}
}

extension View {
    /// The grid photos are picked in: a swipe picks while `pick` is given. Its cells say where they are with `swipePickCell`.
    func swipePick(_ pick: SwipePick?) -> some View {
        #if targetEnvironment(macCatalyst)
        self
        #else
        modifier(SwipePicking(pick: pick))
        #endif
    }

    /// One cell of a `swipePick` grid, the `index`-th photo.
    func swipePickCell(_ index: Int) -> some View {
        #if targetEnvironment(macCatalyst)
        self
        #else
        modifier(SwipePickCell(index: index))
        #endif
    }
}

#if !targetEnvironment(macCatalyst)
/// Where the cells on screen are, by index, in the grid's own space: written by the cells, read by the swipe. Not observed:
/// a cell moving redraws nothing.
final class SwipePickFrames {
    static let space = "swipe-pick"
    var byIndex: [Int: CGRect] = [:]
}

extension EnvironmentValues {
    @Entry var swipePickFrames: SwipePickFrames?
}

private struct SwipePicking: ViewModifier {
    let pick: SwipePick?
    @State private var frames = SwipePickFrames()

    func body(content: Content) -> some View {
        // Always in place, picking or not, so starting 选择 does not make the grid's cells anew.
        content
            .coordinateSpace(.named(SwipePickFrames.space))
            .environment(\.swipePickFrames, frames)
            .background { SwipePickSurface(pick: pick, frames: frames) }
    }
}

private struct SwipePickCell: ViewModifier {
    let index: Int
    @Environment(\.swipePickFrames) private var frames

    func body(content: Content) -> some View {
        if let frames {
            content
                .background {
                    GeometryReader { geometry in
                        let frame = geometry.frame(in: .named(SwipePickFrames.space))
                        Color.clear
                            .onAppear { frames.byIndex[index] = frame }
                            .onChange(of: frame) { _, newFrame in frames.byIndex[index] = newFrame }
                            .onDisappear { frames.byIndex[index] = nil }
                    }
                    .allowsHitTesting(false)
                }
        } else {
            content
        }
    }
}

/// A view as large as the grid, behind it: its own coordinates are the grid's, and it puts the swipe on the scroll view the
/// grid is in.
private struct SwipePickSurface: UIViewRepresentable {
    let pick: SwipePick?
    let frames: SwipePickFrames

    func makeUIView(context: Context) -> SwipePickView { SwipePickView(frames: frames) }
    func updateUIView(_ v: SwipePickView, context: Context) { v.pick = pick }
    static func dismantleUIView(_ v: SwipePickView, coordinator: ()) { v.detach() }
}

final class SwipePickView: UIView, UIGestureRecognizerDelegate {
    /// Given anew each time the grid is drawn (as the finger picks, too): the swipe under way goes on with it.
    var pick: SwipePick? {
        didSet { if pan.isEnabled != (pick != nil) { pan.isEnabled = pick != nil } }
    }
    private let frames: SwipePickFrames
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
    private weak var scroll: UIScrollView?
    private var link: CADisplayLink?
    private let tick = UISelectionFeedbackGenerator()

    /// The swipe under way: where it set off, where the finger is, whether it picks or takes off, what was picked before it.
    private struct Run {
        let start: Int
        var at: Int?
        let adding: Bool
        let before: [String]
        var now: [String]
        var told = false
    }
    private var run: Run?
    private var down: CGPoint?

    init(frames: SwipePickFrames) {
        self.frames = frames
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.isEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return detach() }
        var v = superview
        while let s = v, !(s is UIScrollView) { v = s.superview }
        guard let s = v as? UIScrollView, s !== scroll else { return }
        detach()
        s.addGestureRecognizer(pan)
        scroll = s
    }

    func detach() {
        stop()
        pan.view?.removeGestureRecognizer(pan)
        scroll = nil
    }

    // MARK: which way it sets off

    /// Sideways, from a photo: a swipe. Up or down: the scroll view's, as ever. (UIView's own, which the delegate's is.)
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan else { return super.gestureRecognizerShouldBegin(g) }
        guard let down else { return false }
        let p = pan.location(in: self)
        guard abs(p.x - down.x) > abs(p.y - down.y) else { return false }
        return index(at: down, near: 4) != nil
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if g === pan, pan.numberOfTouches == 0 { down = touch.location(in: self) }
        return true
    }

    /// The scroll view waits until the finger has shown which way it goes.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        g === pan && other === scroll?.panGestureRecognizer
    }

    // MARK: the swipe

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            guard let pick, let down, let i = index(at: down, near: 4) else { return }
            run = Run(start: i, adding: !pick.picked.contains(pick.id(i)), before: pick.picked, now: pick.picked)
            tick.prepare()
            follow()
            let l = CADisplayLink(target: self, selector: #selector(step))
            l.add(to: .main, forMode: .common)
            link = l
        case .changed:
            follow()
        default:
            stop()
        }
    }

    private func stop() {
        link?.invalidate()
        link = nil
        run = nil
    }

    /// The photos from where it set off to the one under the finger, in the order the finger passed them: picked (as far as
    /// the limit), or taken off; every other photo as it was before the swipe.
    private func follow() {
        guard var run, let pick, let i = index(at: pan.location(in: self)), i != run.at else { return }
        run.at = i
        let passed = run.start <= i ? Array(run.start...i) : Array((i...run.start).reversed())
        var out = run.before
        if run.adding {
            var has = Set(out)
            for k in passed where !pick.skips(k) {
                let id = pick.id(k)
                guard !has.contains(id) else { continue }
                if out.count >= pick.limit {
                    if !run.told { pick.full() }
                    run.told = true
                    break
                }
                out.append(id)
                has.insert(id)
            }
        } else {
            let off = Set(passed.map(pick.id))
            out.removeAll { off.contains($0) }
        }
        if out != run.now {
            if out.count != run.now.count { tick.selectionChanged() }
            run.now = out
            pick.set(out)
        }
        self.run = run
    }

    /// The finger at the top or bottom of the grid's window: it scrolls on, the deeper in the faster, picking as it goes.
    @objc private func step(_ l: CADisplayLink) {
        guard run != nil, let s = scroll else { return }
        let y = pan.location(in: s).y - s.contentOffset.y
        let top = s.adjustedContentInset.top, bottom = s.bounds.height - s.adjustedContentInset.bottom
        let zone = min(70, (bottom - top) / 5)
        var speed: CGFloat = 0
        if y < top + zone {
            speed = -Self.speed(top + zone - y, zone)
        } else if y > bottom - zone {
            speed = Self.speed(y - (bottom - zone), zone)
        }
        guard speed != 0 else { return }
        let lowest = -s.adjustedContentInset.top
        let highest = max(lowest, s.contentSize.height + s.adjustedContentInset.bottom - s.bounds.height)
        let to = min(max(s.contentOffset.y + speed * CGFloat(l.targetTimestamp - l.timestamp), lowest), highest)
        if to != s.contentOffset.y { s.contentOffset.y = to }
        follow()
    }

    /// Points a second: slow at the zone's edge, fast at the screen's.
    private static func speed(_ depth: CGFloat, _ zone: CGFloat) -> CGFloat {
        let k = min(1, depth / zone)
        return 120 + 1400 * k * k
    }

    /// The photo under `p` (within `near` points of one, when given); else, without `near`, the nearest one in the nearest row.
    private func index(at p: CGPoint, near: CGFloat? = nil) -> Int? {
        guard let pick else { return nil }
        var best: (i: Int, score: CGFloat)?
        for (i, f) in frames.byIndex where i < pick.count {
            let dx = max(0, f.minX - p.x, p.x - f.maxX), dy = max(0, f.minY - p.y, p.y - f.maxY)
            if let near, dx > near || dy > near { continue }
            let score = dy * 10_000 + dx
            if best == nil || score < best!.score { best = (i, score) }
        }
        return best?.i
    }
}
#endif
