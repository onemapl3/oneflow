import SwiftUI

// 旗标 and 星级 on screen: the marks on a photo cell, the filter bar over a grid, the viewer's bar, and the menus
// that mark one photo or several. The model is in Model/Culling.swift.

/// A photo cell's marks: its flag and its stars. Nothing when it has neither.
struct MarkBadge: View {
    let item: PItem

    var body: some View {
        if item.isMarked {
            HStack(spacing: 3) {
                if item.isFlagged { Image(systemName: "flag.fill") }
                if item.stars > 0 {
                    Image(systemName: "star.fill")
                    Text(verbatim: "\(item.stars)")
                }
            }
            .font(.caption2.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(PF.mark)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.black.opacity(0.55), in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([item.isFlagged ? "旗标" : nil, item.stars > 0 ? "\(item.stars) 星" : nil].compactMap { $0 }.joined(separator: " "))
        }
    }
}

/// 筛选 over a photo grid: 旗标 (only flagged), 星级 (at least so many) and 高星在前. The filters stack, so a first
/// pass with flags can be narrowed by stars. Glass chips: the row floats over the photos that scroll under it.
struct CullingBar: View {
    @Binding var culling: Culling
    /// Photos showing, and in all.
    let shown: Int
    let total: Int

    var body: some View {
        GlassGroup(spacing: 8) {
            row
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .sensoryFeedback(.selection, trigger: culling)
    }

    private var row: some View {
        HStack(spacing: 8) {
            Button { culling.flagged.toggle() } label: {
                chip("旗标", systemImage: culling.flagged ? "flag.fill" : "flag", on: culling.flagged)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(culling.flagged ? .isSelected : [])
            .accessibilityIdentifier("cull-flag")
            Menu {
                Picker("星级", selection: $culling.minStars) {
                    Text("不限星级").tag(0)
                    Text("5 星").tag(5)
                    ForEach([4, 3, 2, 1], id: \.self) { n in Text("\(n) 星以上").tag(n) }
                }
            } label: {
                chip(starsTitle, systemImage: culling.minStars > 0 ? "star.fill" : "star", on: culling.minStars > 0)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("cull-stars")
            Button { culling.byStars.toggle() } label: {
                chip("高星在前", systemImage: "arrow.down", on: culling.byStars)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(culling.byStars ? .isSelected : [])
            .accessibilityIdentifier("cull-sort")
            Spacer(minLength: 4)
            // How many are left, only while filtering (the title says how many there are).
            if culling.narrows {
                Text(verbatim: "\(shown)/\(total)")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .glassBackground(in: .capsule)
                    .accessibilityIdentifier("cull-count")
            }
        }
    }

    private var starsTitle: String {
        switch culling.minStars {
        case 0: return "星级"
        case 5: return "5 星"
        default: return "\(culling.minStars) 星以上"
        }
    }

    private func chip(_ title: String, systemImage: String, on: Bool) -> some View {
        Label(title, systemImage: systemImage)
            .font(.subheadline.weight(on ? .semibold : .regular))
            .labelStyle(ChipLabel())
            .foregroundStyle(on ? Color.accentColor : Color.primary)
            .padding(.horizontal, 11)
            .frame(height: 32)
            .glassBackground(in: .capsule, tint: on ? Color.accentColor.opacity(0.25) : nil)
            .contentShape(Capsule())
    }
}

private struct ChipLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// The viewer's 旗标 and 星级 for the photo on screen. The flag toggles; a star gives that many, the same star again
/// takes them away.
struct RatingBar: View {
    let item: PItem
    let onFlag: () -> Void
    let onStars: (Int) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onFlag) {
                Image(systemName: item.isFlagged ? "flag.fill" : "flag")
                    .foregroundStyle(item.isFlagged ? PF.mark : Color.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(item.isFlagged ? "取消旗标" : "标旗")
            .accessibilityAddTraits(item.isFlagged ? .isSelected : [])
            .accessibilityIdentifier("viewer-flag")
            Rectangle().fill(.white.opacity(0.25)).frame(width: 1, height: 20).padding(.horizontal, 4)
            ForEach(1...5, id: \.self) { n in
                Button { onStars(item.stars == n ? 0 : n) } label: {
                    Image(systemName: n <= item.stars ? "star.fill" : "star")
                        .foregroundStyle(n <= item.stars ? PF.mark : Color.white.opacity(0.85))
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(n) 星")
                .accessibilityAddTraits(n <= item.stars ? .isSelected : [])
                .accessibilityIdentifier("viewer-star-\(n)")
            }
        }
        .font(.system(size: 19, weight: .medium))
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .glassBackground(in: .capsule)
        .sensoryFeedback(.selection, trigger: item.stars)
        .sensoryFeedback(.selection, trigger: item.isFlagged)
    }
}

/// 标旗 and 星级 in a menu, for one photo (its long-press menu) or several (选择).
struct MarkMenuItems: View {
    let items: [PItem]
    let onFlag: (Bool) -> Void
    let onStars: (Int) -> Void

    var body: some View {
        let flagged = !items.isEmpty && items.allSatisfy(\.isFlagged)
        let stars = Set(items.map(\.stars))
        let same = stars.count == 1 ? stars.first : nil
        Button(flagged ? "取消旗标" : "标旗", systemImage: flagged ? "flag.slash" : "flag") { onFlag(!flagged) }
        Menu {
            ForEach([5, 4, 3, 2, 1], id: \.self) { n in
                if same == n {
                    Button("\(n) 星", systemImage: "checkmark") { onStars(n) }
                } else {
                    Button("\(n) 星") { onStars(n) }
                }
            }
            if stars != [0] {
                Button("清除星级", systemImage: "star.slash") { onStars(0) }
            }
        } label: {
            Label(same.map { $0 > 0 ? "星级：\($0) 星" : "星级" } ?? "星级", systemImage: "star")
        }
    }
}

/// 旗标和星级 for the photos picked in 选择.
struct MarkMenu: View {
    let items: [PItem]
    let onFlag: (Bool) -> Void
    let onStars: (Int) -> Void

    var body: some View {
        Menu {
            MarkMenuItems(items: items, onFlag: onFlag, onStars: onStars)
        } label: {
            Label("旗标和星级", systemImage: "star")
        }
        .disabled(items.isEmpty)
        .accessibilityIdentifier("mark-selected")
    }
}
