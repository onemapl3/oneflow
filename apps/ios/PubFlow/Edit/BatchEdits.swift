import Photos
import SwiftUI

// Edits on many photos at once, the small pieces the grids use, and `EditView`, the editor's entry point.

/// The adjustments last copied with 拷贝调整, for 粘贴调整.
@MainActor
final class EditClipboard: ObservableObject {
    static let shared = EditClipboard()
    @Published var edits: CopiedEdits?
}

struct CopiedEdits {
    private var color: Adjust?
    private var alignment: Upright?

    init?(_ adjust: Adjust?, geo: Geo) {
        if var sliders = adjust, !sliders.changed.isEmpty {
            sliders.film = nil
            color = sliders
        }
        if geo.upright != Upright() { alignment = geo.upright }
        if color == nil && alignment == nil { return nil }
    }

    func paste(into adjust: inout Adjust, geo: inout Geo) {
        if var color {
            color.film = adjust.film
            adjust = color
        }
        if let alignment { geo.upright = alignment }
    }
}

extension PItem {
    var copiedEdits: CopiedEdits? { CopiedEdits(adjust, geo: geo) }
}

extension Store {
    /// Saves one photo's crop, rotation, flip and adjustments together (one undo step, one save).
    func setEdits(geo: Geo, adjust: Adjust?, for id: String, in pid: UUID) {
        let a = (adjust?.isNeutral ?? true) ? nil : adjust
        update(pid) { p in
            guard let i = p.items.firstIndex(where: { $0.id == id }) else { return }
            p.items[i].geo = geo
            p.items[i].adjust = a
        }
    }

    /// Changes several photos in one step. Returns the project as it was, for undo (`restore`).
    @discardableResult
    func editItems(_ ids: [String], in pid: UUID, _ change: (inout PItem) -> Void) -> Project? {
        let before = project(pid)
        let set = Set(ids)
        update(pid) { p in
            for i in p.items.indices where set.contains(p.items[i].id) { change(&p.items[i]) }
        }
        return before
    }

    /// 粘贴调整: the same light and color on every photo; their crops and 胶片校色 stay their own.
    @discardableResult
    func pasteAdjust(_ edits: CopiedEdits, to ids: [String], in pid: UUID) -> Project? {
        editItems(ids, in: pid) { it in
            var color = it.adjust ?? Adjust()
            edits.paste(into: &color, geo: &it.geo)
            it.adjust = color.isNeutral ? nil : color
        }
    }

    /// 旋转: a quarter turn counter-clockwise for each photo (film scans come in sideways).
    @discardableResult
    func rotateItems(_ ids: [String], in pid: UUID) -> Project? {
        editItems(ids, in: pid) { $0.geo.rotateCCW() }
    }

    /// 复原: back to the original for each photo.
    @discardableResult
    func resetEdits(_ ids: [String], in pid: UUID) -> Project? {
        editItems(ids, in: pid) { it in
            it.geo = Geo()
            var a = Adjust()
            a.film = it.adjust?.film
            it.adjust = a.isNeutral ? nil : a
        }
    }

    /// 自动增强: runs 自动 on each photo and writes the values into its sliders (other sliders stay).
    /// Returns the project as it was and how many photos changed.
    func autoEnhance(_ ids: [String], in pid: UUID, library: PhotoLibrary) async -> (before: Project?, count: Int) {
        let before = project(pid)
        var found: [String: Adjust] = [:]
        for id in ids {
            guard let src = await PhotoSource.load(id: id, library: library, maxPixel: 1024) else { continue }
            let auto = await Task.detached(priority: .userInitiated) {
                Edits.auto(CIImage(cgImage: src.image))
            }.value
            if !auto.isNeutral { found[id] = auto }
        }
        guard !found.isEmpty else { return (before, 0) }
        update(pid) { p in
            for i in p.items.indices {
                guard let auto = found[p.items[i].id] else { continue }
                var a = p.items[i].adjust ?? Adjust()
                for k in auto.changed { a[k] = auto[k] }
                p.items[i].adjust = a
            }
        }
        return (before, found.count)
    }
}

extension Project {
    /// Photos changed in the editor (the 已编辑 filter).
    var editedItems: [PItem] { items.filter(\.isEdited) }
}

/// Just the edited photos, in order.
func editedOnly(_ items: [PItem]) -> [PItem] { items.filter(\.isEdited) }

/// Batch edits for a selection, as one menu for a selection toolbar.
struct BatchEditMenu: View {
    let pid: UUID
    let ids: [String]
    /// 编辑照片 for one photo picked (the editor, opened on 调整).
    var onEditOne: ((String) -> Void)?
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster
    @ObservedObject private var clipboard = EditClipboard.shared
    @State private var working = false

    var body: some View {
        Menu {
            if ids.count == 1, let onEditOne {
                Button("编辑照片…", systemImage: "slider.horizontal.3") { onEditOne(ids[0]) }
                    .accessibilityIdentifier("batch-edit-one")
                Divider()
            }
            if ids.count == 1, let edits = store.project(pid)?.item(ids[0])?.copiedEdits {
                Button("拷贝调整", systemImage: "doc.on.doc") {
                    clipboard.edits = edits
                    toaster.show("已拷贝调整")
                }
            }
            if let edits = clipboard.edits {
                Button("粘贴调整（\(ids.count) 张）", systemImage: "doc.on.clipboard") {
                    finish(store.pasteAdjust(edits, to: ids, in: pid), "已粘贴到 \(ids.count) 张")
                }
            }
            Button("向左旋转 90°", systemImage: "rotate.left") {
                finish(store.rotateItems(ids, in: pid), "已旋转 \(ids.count) 张")
            }
            Button("自动调整", systemImage: "wand.and.stars") {
                working = true
                Task {
                    let r = await store.autoEnhance(ids, in: pid, library: library)
                    working = false
                    if r.count == 0 { toaster.show("所选照片无需自动调整") } else { finish(r.before, "已自动调整 \(r.count) 张") }
                }
            }
            Divider()
            Button("复原编辑", systemImage: "arrow.uturn.backward", role: .destructive) {
                finish(store.resetEdits(ids, in: pid), "已复原 \(ids.count) 张")
            }
        } label: {
            if working {
                ProgressView()
            } else {
                Label("编辑", systemImage: "slider.horizontal.3")
            }
        }
        .disabled(ids.isEmpty || working)
        .accessibilityIdentifier("batch-edit")
    }

    private func finish(_ before: Project?, _ text: String) {
        guard let before else { return }
        toaster.show(text) { store.restore(before) }
    }
}

/// A tiny glass badge for grid cells: the photo has edits (the original is untouched).
struct EditedBadge: View {
    var body: some View {
        Image(systemName: "slider.horizontal.3")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .padding(5)
            .glassBackground(in: .circle)
            .accessibilityElement()
            .accessibilityLabel("已编辑")
            .accessibilityIdentifier("edited-badge")
    }
}

/// The editor as the rest of the app opens it: from an 编辑 button, on 调整 (as Photos does).
struct EditView: View {
    let pid: UUID
    let id: String
    var tab: EditTab = .crop
    @EnvironmentObject private var toaster: Toaster

    var body: some View {
        #if targetEnvironment(macCatalyst)
        // The Mac's desktop layout: the photo in the middle, the sliders in a column on the right (MacPhotoEditor.swift).
        MacPhotoEditor(pid: pid, id: id, startTab: tab) { edited in
            toaster.show(edited ? "已保存，原图不变" : "已复原")
        }
        #else
        PhotoEditor(pid: pid, id: id, startTab: tab) { edited in
            toaster.show(edited ? "已保存，原图不变" : "已复原")
        }
        #endif
    }
}
