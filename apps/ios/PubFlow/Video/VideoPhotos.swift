import SwiftUI

/// 添加照片: the project's photos (videos left out), by collection, picked in the order tapped (the numbers say where
/// each goes); a photo already in the video can be picked again (it comes twice).
struct VideoPhotoPicker: View {
    let pid: UUID
    /// The collection to start on; nil: all the project's photos.
    let cid: UUID?
    /// Photos the video has already (marked, still pickable: a photo may come twice).
    var have: Set<String> = []
    let onPick: ([String]) -> Void
    @EnvironmentObject private var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var shown: UUID?
    @State private var started = false
    @State private var picked: [String] = []

    var body: some View {
        let p = store.project(pid)
        let pool = (shown.flatMap { p?.collection($0)?.ids } ?? p?.items.map(\.id) ?? []).filter { p?.item($0).map { !$0.isVideo } ?? false }
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 3)], spacing: 3) {
                    ForEach(Array(pool.enumerated()), id: \.element) { i, id in
                        if let item = p?.item(id) {
                            let n = picked.firstIndex(of: id)
                            Button {
                                if let n { picked.remove(at: n) } else { picked.append(id) }
                            } label: {
                                ItemThumb(item: item, side: 200)
                                    .aspectRatio(1, contentMode: .fill)
                                    .frame(minWidth: 0, maxWidth: .infinity)
                                    .clipped()
                                    .overlay(alignment: .bottomLeading) {
                                        if have.contains(id) {
                                            Text("已在视频中").font(.caption2.weight(.medium)).foregroundStyle(.white)
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .background(.black.opacity(0.55), in: Capsule())
                                                .padding(5)
                                        }
                                    }
                                    .overlay(alignment: .topTrailing) {
                                        Text(n.map { "\($0 + 1)" } ?? "")
                                            .font(.caption.weight(.bold)).monospacedDigit()
                                            .foregroundStyle(.white)
                                            .frame(width: 24, height: 24)
                                            .background(n == nil ? Color.black.opacity(0.25) : Color.accentColor, in: Circle())
                                            .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                                            .padding(5)
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(n == nil ? "照片" : "已选第 \(n! + 1) 张")
                            .accessibilityIdentifier("pick-\(id)")
                            .swipePickCell(i)
                        }
                    }
                }
                .swipePick(SwipePick(count: pool.count, id: { pool[$0] }, picked: picked, set: { picked = $0 }))
            }
            .navigationTitle("添加照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .principal) {
                    Menu {
                        Button("全部照片") { shown = nil }
                        ForEach(p?.collections ?? []) { c in Button(c.name) { shown = c.id } }
                    } label: {
                        HStack(spacing: 4) {
                            Text(shown.flatMap { p?.collection($0)?.name } ?? "全部照片").font(.headline)
                            Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.primary)
                    }
                    .accessibilityIdentifier("pick-collection")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(picked.isEmpty ? "添加" : "添加（\(picked.count)）") {
                        onPick(picked)
                        dismiss()
                    }
                    .disabled(picked.isEmpty)
                    .accessibilityIdentifier("pick-done")
                }
            }
            .onAppear {
                if !started {
                    shown = cid
                    started = true
                }
            }
        }
    }
}
