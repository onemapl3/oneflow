import SwiftUI
import UIKit

// The Mac version runs from macOS 15 (project.yml: Mac Catalyst 15 = iOS 18); iPhone and iPad need 26.1, so there every
// branch below takes the 26 path and nothing changes. On a Mac before 26 there is no Liquid Glass: the same places get
// the older look, a material behind the content and the bordered button styles, with nothing left out.

extension View {
    /// The glass behind a control or a label (`glassEffect(.regular, in:)`), tinted when `tint` is given.
    @ViewBuilder
    func glassBackground<S: Shape>(in shape: S, tint: Color? = nil) -> some View {
        if #available(iOS 26, *) {
            glassEffect(tint.map { Glass.regular.tint($0) } ?? .regular, in: shape)
        } else {
            background {
                ZStack {
                    shape.fill(.regularMaterial)
                    if let tint { shape.fill(tint) }
                }
            }
        }
    }

    /// `.buttonStyle(.glass)`; `shape` as `.buttonBorderShape` after it.
    @ViewBuilder
    func glassButton(_ shape: ButtonBorderShape? = nil) -> some View {
        if #available(iOS 26, *) {
            if let shape { buttonStyle(.glass).buttonBorderShape(shape) } else { buttonStyle(.glass) }
        } else {
            buttonStyle(.bordered).buttonBorderShape(shape ?? .capsule)
        }
    }

    /// `.buttonStyle(.glassProminent)`.
    @ViewBuilder
    func glassProminentButton() -> some View {
        if #available(iOS 26, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        }
    }

    /// A bar along an edge of a scroll view (`safeAreaBar`); before 26 the plain inset.
    @ViewBuilder
    func edgeBar<Bar: View>(_ edge: VerticalEdge, @ViewBuilder bar: () -> Bar) -> some View {
        if #available(iOS 26, *) {
            safeAreaBar(edge: edge, content: bar)
        } else {
            safeAreaInset(edge: edge, content: bar)
        }
    }

    /// The tab bar shrinks while scrolling down (26 only).
    @ViewBuilder
    func tabBarShrinksOnScroll() -> some View {
        if #available(iOS 26, *) { tabBarMinimizeBehavior(.onScrollDown) } else { self }
    }

    /// A soft edge at the top of a scroll view and none at the bottom (26 only).
    @ViewBuilder
    func quietScrollEdges() -> some View {
        if #available(iOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .top).scrollEdgeEffectHidden(true, for: .bottom)
        } else {
            self
        }
    }
}

/// `GlassEffectContainer`: glass shapes inside it blend; before 26 the content as it is.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat?
    @ViewBuilder var content: Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

/// `ToolbarSpacer`: on 26 it splits the toolbar's glass groups; before 26 a flexible one is a plain spacer and a fixed one
/// is nothing (there are no groups to split).
struct ToolbarGap: ToolbarContent {
    enum Kind { case fixed, flexible }
    var kind: Kind
    var placement: ToolbarItemPlacement

    init(_ kind: Kind = .flexible, placement: ToolbarItemPlacement = .automatic) {
        self.kind = kind
        self.placement = placement
    }

    var body: some ToolbarContent {
        if #available(iOS 26, *) {
            ToolbarSpacer(kind == .fixed ? .fixed : .flexible, placement: placement)
        } else {
            ToolbarItem(placement: placement) {
                if kind == .flexible { Spacer() }
            }
        }
    }
}

extension ToolbarContent {
    /// The toolbar item without the glass it would share with its neighbours (26 only).
    @ToolbarContentBuilder
    func ownBackgroundHidden() -> some ToolbarContent {
        if #available(iOS 26, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

extension UIWindowScene {
    /// The window's size: `effectiveGeometry` on 26, the scene's coordinate space before.
    var windowBounds: CGRect {
        if #available(iOS 26, *) { return effectiveGeometry.coordinateSpace.bounds }
        return coordinateSpace.bounds
    }
}
