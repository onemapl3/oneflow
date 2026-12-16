import SwiftUI
import UIKit


/// A key a page answers while it is on screen. Off (`enabled` false) it is not taken from anything else.
struct MacKey {
    let title: String
    let key: KeyEquivalent
    var modifiers: EventModifiers = []
    var enabled = true
    let run: () -> Void
}

extension View {
    /// The page's keys, as buttons nobody sees (the way ⌘+ ⌘− for the grid size are done). Mac only.
    /// The arrows go another way (`ArrowKeys`): a scroll view under them takes them before SwiftUI's shortcuts would.
    @ViewBuilder
    func macKeys(_ keys: [MacKey]) -> some View {
        #if targetEnvironment(macCatalyst)
        let arrows = keys.filter { ArrowKeyView.input($0.key) != nil }
        let others = keys.filter { ArrowKeyView.input($0.key) == nil }
        background {
            ZStack {
                ForEach(others.indices, id: \.self) { i in
                    let k = others[i]
                    Button(k.title, action: k.run)
                        .keyboardShortcut(k.key, modifiers: k.modifiers)
                        .disabled(!k.enabled)
                }
            }
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .background { if !arrows.isEmpty { ArrowKeys(keys: arrows).frame(width: 0, height: 0).accessibilityHidden(true) } }
        #else
        self
        #endif
    }
}

#if targetEnvironment(macCatalyst)
/// ← → ↑ ↓ for a page. On the Mac a scroll view (the grid, the viewer's pages) has the arrows before any SwiftUI
/// shortcut, so they never reach one; key commands that ask for priority over that do, from a view that holds the
/// keyboard while the page's arrows are on (never from a field being typed in).
private struct ArrowKeys: UIViewRepresentable {
    let keys: [MacKey]
    func makeUIView(context: Context) -> ArrowKeyView { ArrowKeyView() }
    func updateUIView(_ v: ArrowKeyView, context: Context) { v.keys = keys }
}

final class ArrowKeyView: UIView {
    var keys: [MacKey] = [] { didSet { DispatchQueue.main.async { [weak self] in self?.claim() } } }

    static func input(_ k: KeyEquivalent) -> String? {
        switch k.character {
        case KeyEquivalent.leftArrow.character: UIKeyCommand.inputLeftArrow
        case KeyEquivalent.rightArrow.character: UIKeyCommand.inputRightArrow
        case KeyEquivalent.upArrow.character: UIKeyCommand.inputUpArrow
        case KeyEquivalent.downArrow.character: UIKeyCommand.inputDownArrow
        default: nil
        }
    }

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        claim()
    }

    /// While a page slides in (the viewer opening) the keyboard can't be taken yet: try again a few times.
    private func claim(tries: Int = 8) {
        guard window != nil else { return }
        let on = keys.contains(where: \.enabled)
        if !on {
            if isFirstResponder { resignFirstResponder() }
        } else if !isFirstResponder, !(UIResponder.pfCurrent is UITextInput), !becomeFirstResponder(), tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.claim(tries: tries - 1) }
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        keys.filter(\.enabled).compactMap { k in
            guard let input = Self.input(k.key) else { return nil }
            let c = UIKeyCommand(input: input, modifierFlags: [], action: #selector(pressed(_:)))
            c.wantsPriorityOverSystemBehavior = true
            return c
        }
    }

    @objc private func pressed(_ c: UIKeyCommand) {
        keys.first { $0.enabled && Self.input($0.key) == c.input }?.run()
    }

    /// Edit › Select All (⌘A) comes to the view with the keyboard, this one in the grid; the grid sets it while its ⌘A
    /// is on (`MenuSelectAll`, MacGridEditing.swift).
    static var selectAll: (() -> Void)?
    static weak var selectAllOwner: AnyObject?

    override func canPerformAction(_ a: Selector, withSender sender: Any?) -> Bool {
        if a == #selector(UIResponderStandardEditActions.selectAll(_:)) { return Self.selectAll != nil }
        return super.canPerformAction(a, withSender: sender)
    }

    override func selectAll(_ sender: Any?) { Self.selectAll?() }
}

private extension UIResponder {
    private static weak var pfFound: UIResponder?
    /// What has the keyboard now (a field being typed in is left alone).
    static var pfCurrent: UIResponder? {
        pfFound = nil
        UIApplication.shared.sendAction(#selector(pfFind), to: nil, from: nil, for: nil)
        return pfFound
    }
    @objc private func pfFind() { UIResponder.pfFound = self }
}
#endif

enum MacMarkKeys {
    /// 0–5 for the stars (0 clears them) and P or . for the flag, as Lightroom (P, the numbers) and Photos (.) have them.
    static func keys(enabled: Bool, stars: @escaping (Int) -> Void, flag: @escaping () -> Void) -> [MacKey] {
        (0...5).map { n in
            MacKey(title: n == 0 ? "清除星级" : "\(n) 星", key: KeyEquivalent(Character("\(n)")), enabled: enabled) { stars(n) }
        } + [
            MacKey(title: "旗标", key: "p", enabled: enabled, run: flag),
            MacKey(title: "旗标", key: ".", enabled: enabled, run: flag),
        ]
    }
}

// MARK: - a grid's highlighted photo

/// The photo a grid's arrows move (Mac only): a ring round it, as in Photos.
struct GridCursorRing: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content.overlay {
            if on {
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityValue(on ? "当前" : "")
    }
}

/// Which of a grid's photos are on screen, kept outside SwiftUI's state so scrolling does not redraw the grid; the
/// arrows start from the first of them.
final class GridSeen {
    private(set) var ids = Set<String>()
    func set(_ id: String, _ on: Bool) {
        if on { ids.insert(id) } else { ids.remove(id) }
    }
}

/// The arrow keys and the rest on a photo grid (Mac only). `ids` is the order shown; the grid's columns come from its
/// width, the tile size and the spacing, as `GridItem.adaptive` lays them out.
struct GridKeys: ViewModifier {
    let ids: [String]
    @Binding var cursor: String?
    let tile: Double
    let spacing: CGFloat
    let seen: GridSeen
    let enabled: Bool
    let selecting: Bool
    /// Space or Return: open the photo (or, in 选择, Space picks it).
    let open: (String) -> Void
    let pick: (String) -> Void
    /// Esc: end 选择.
    let escape: () -> Void
    /// The photos 0–5 and P/. are for: the picked ones in 选择, else the highlighted one.
    let marked: () -> [String]
    let stars: ([String], Int) -> Void
    let flag: ([String]) -> Void
    @State private var width: CGFloat = 0

    private var columns: Int {
        max(1, Int((width + spacing) / (CGFloat(tile) + spacing)))
    }

    func body(content: Content) -> some View {
        #if targetEnvironment(macCatalyst)
        ScrollViewReader { proxy in
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                .onChange(of: cursor) { _, id in
                    guard let id else { return }
                    // As little as it takes to show it.
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) }
                }
                .macKeys(keys)
        }
        #else
        content
        #endif
    }

    private var keys: [MacKey] {
        let has = enabled && !ids.isEmpty
        let target = marked()
        return [
            MacKey(title: "左", key: .leftArrow, enabled: has) { move(-1) },
            MacKey(title: "右", key: .rightArrow, enabled: has) { move(1) },
            MacKey(title: "上", key: .upArrow, enabled: has) { move(-columns) },
            MacKey(title: "下", key: .downArrow, enabled: has) { move(columns) },
            MacKey(title: "打开", key: .space, enabled: has) {
                guard let c = current else { return start() }
                selecting ? pick(c) : open(c)
            },
            MacKey(title: "打开", key: .return, enabled: has && !selecting) {
                guard let c = current else { return start() }
                open(c)
            },
            MacKey(title: "完成", key: .escape, enabled: enabled && selecting, run: escape),
        ] + MacMarkKeys.keys(enabled: enabled && !target.isEmpty,
                             stars: { n in stars(target, n) },
                             flag: { flag(target) })
    }

    private var current: String? { cursor.flatMap { ids.contains($0) ? $0 : nil } }

    /// Nothing highlighted yet: the first photo on screen.
    private func start() {
        cursor = ids.first { seen.ids.contains($0) } ?? ids.first
    }

    private func move(_ by: Int) {
        guard let c = current, let i = ids.firstIndex(of: c) else { return start() }
        let j = i + by
        // Up from the top row or down past the last stays put; along a row it goes on into the next one.
        guard ids.indices.contains(j) else {
            if by > 0, abs(by) > 1, i / columns < (ids.count - 1) / columns { cursor = ids.last }
            return
        }
        cursor = ids[j]
    }
}

extension View {
    /// See `GridKeys`.
    func gridKeys(ids: [String], cursor: Binding<String?>, tile: Double, spacing: CGFloat, seen: GridSeen, enabled: Bool,
                  selecting: Bool, open: @escaping (String) -> Void, pick: @escaping (String) -> Void,
                  escape: @escaping () -> Void, marked: @escaping () -> [String],
                  stars: @escaping ([String], Int) -> Void, flag: @escaping ([String]) -> Void) -> some View {
        modifier(GridKeys(ids: ids, cursor: cursor, tile: tile, spacing: spacing, seen: seen, enabled: enabled,
                          selecting: selecting, open: open, pick: pick, escape: escape, marked: marked, stars: stars,
                          flag: flag))
    }

    /// A grid cell: the ring when it is the highlighted photo, and whether it is on screen (for the arrows' start).
    @ViewBuilder
    func gridCell(_ id: String, cursor: String?, seen: GridSeen) -> some View {
        #if targetEnvironment(macCatalyst)
        modifier(GridCursorRing(on: cursor == id))
            .onScrollVisibilityChange(threshold: 0.6) { seen.set(id, $0) }
        #else
        self
        #endif
    }
}
