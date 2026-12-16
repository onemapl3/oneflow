import SwiftUI

struct GridScroll: Equatable {
    /// Scrolling down through the photos: the row over the grid is away.
    var away = false
}

struct QuietChrome: ViewModifier {
    @Binding var scroll: GridScroll
    /// Off while choosing photos (选择): everything stays.
    var enabled = true
    /// Where the scroll last turned, and which way it goes now.
    @State private var anchor: CGFloat = 0
    @State private var down = true

    /// How far to scroll one way before the row goes, or comes back.
    private let travel: CGFloat = 36

    private struct Spot: Equatable {
        /// The scroll view's own offset.
        var y: CGFloat
        /// How far below the top of the photos.
        var fromTop: CGFloat
    }

    func body(content: Content) -> some View {
        content
            .quietScrollEdges()
            .onScrollGeometryChange(for: Spot.self) { g in
                Spot(y: g.contentOffset.y, fromTop: g.contentOffset.y + g.contentInsets.top)
            } action: { old, new in
                follow(old, new)
            }
            .onChange(of: enabled) { _, on in
                if !on { set(GridScroll()) }
            }
    }

    private func follow(_ old: Spot, _ new: Spot) {
        guard enabled, new.y != old.y else { return }
        var next = scroll
        if new.fromTop < travel {
            // At the top everything is there.
            anchor = new.y
            next.away = false
        } else {
            let goingDown = new.y > old.y
            if goingDown != down {
                down = goingDown
                anchor = old.y
            }
            if down && new.y - anchor > travel { next.away = true }
            if !down && anchor - new.y > travel { next.away = false }
        }
        set(next)
    }

    private func set(_ next: GridScroll) {
        guard next != scroll else { return }
        withAnimation(.smooth(duration: 0.25)) { scroll = next }
    }
}

extension View {
    /// See `GridScroll`. Put on the grid's ScrollView.
    func quietChrome(_ scroll: Binding<GridScroll>, enabled: Bool = true) -> some View {
        modifier(QuietChrome(scroll: scroll, enabled: enabled))
    }

    /// A row shown over a grid that steps aside while scrolling down (`GridScroll.away`) without giving up its
    /// place, so the photos under it do not move.
    func awayWhileScrolling(_ away: Bool) -> some View {
        opacity(away ? 0 : 1)
            .allowsHitTesting(!away)
            .accessibilityHidden(away)
    }
}
