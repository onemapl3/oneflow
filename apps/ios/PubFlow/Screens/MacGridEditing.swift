import SwiftUI
import UIKit


/// A tap that knows the keys held with it (⌘, ⇧). Mac only; elsewhere a plain tap.
struct ModifierTap: UIGestureRecognizerRepresentable {
    let action: (UIKeyModifierFlags) -> Void

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer { UITapGestureRecognizer() }

    func handleUIGestureRecognizerAction(_ r: UITapGestureRecognizer, context: Context) {
        if r.state == .ended { action(r.modifierFlags) }
    }
}

extension View {
    /// A tap on a grid cell, with the modifier keys held on the Mac.
    @ViewBuilder
    func macTap(_ action: @escaping (UIKeyModifierFlags) -> Void) -> some View {
        #if targetEnvironment(macCatalyst)
        gesture(ModifierTap(action: action))
        #else
        onTapGesture { action([]) }
        #endif
    }
}

/// The batch edits a grid's menu and keys run, each with its toast (and 撤销 in the toast, as the bottom bar's 编辑 menu).
@MainActor
struct GridEdits {
    let pid: UUID
    let store: Store
    let library: PhotoLibrary
    let toaster: Toaster

    /// The adjustments of one photo, to paste on others (its 胶片校色 stays its own).
    func canCopy(_ ids: [String]) -> Bool {
        ids.count == 1 && store.project(pid)?.item(ids[0])?.copiedEdits != nil
    }

    func copy(_ ids: [String]) {
        guard ids.count == 1, let edits = store.project(pid)?.item(ids[0])?.copiedEdits else { return }
        EditClipboard.shared.edits = edits
        toaster.show("已拷贝调整")
    }

    func paste(_ ids: [String]) {
        guard let edits = EditClipboard.shared.edits, !ids.isEmpty else { return }
        finish(store.pasteAdjust(edits, to: ids, in: pid), "已粘贴到 \(ids.count) 张")
    }

    func rotate(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        finish(store.rotateItems(ids, in: pid), "已旋转 \(ids.count) 张")
    }

    func reset(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        finish(store.resetEdits(ids, in: pid), "已复原 \(ids.count) 张")
    }

    func auto(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        if ids.count > 1 { toaster.show("正在自动调整 \(ids.count) 张…") }
        Task {
            let r = await store.autoEnhance(ids, in: pid, library: library)
            if r.count == 0 { toaster.show(ids.count == 1 ? "此照片无需自动调整" : "所选照片无需自动调整") } else { finish(r.before, "已自动调整 \(r.count) 张") }
        }
    }

    private func finish(_ before: Project?, _ text: String) {
        guard let before else { return }
        let store = store
        toaster.show(text) { store.restore(before) }
    }

    @discardableResult
    func remove(_ ids: [String], from cid: UUID) -> Bool {
        guard let removal = store.remove(ids, from: cid, in: pid) else { return false }
        toaster.show("已从「\(removal.collection.name)」移出 \(removal.ids.count) 张，照片仍在项目中") { [store] in
            store.putBack(removal)
        }
        return true
    }
}

#if targetEnvironment(macCatalyst)
struct MacCollectionActions: View {
    let project: Project
    let ids: [String]
    let edits: GridEdits
    var excluding: UUID?
    var onChange: () -> Void = {}

    var body: some View {
        let selected = Set(ids)
        ForEach(project.collections.filter { $0.id != excluding }) { collection in
            actions(collection, selected)
        }
    }

    @ViewBuilder
    private func actions(_ collection: PCollection, _ selected: Set<String>) -> some View {
        let count = selected.intersection(collection.ids).count
        let name = "「\(collection.name)」"
        if count > 0 {
            let suffix = ids.count > 1 ? "（\(count) 张）" : ""
            Button("移出合集\(name)\(suffix)", systemImage: count == ids.count ? "checkmark" : "minus.circle") {
                if edits.remove(ids, from: collection.id) { onChange() }
            }
        }
        if count < ids.count {
            Button(count == 0 ? collection.name : "加入合集\(name)（\(ids.count - count) 张）", systemImage: "plus") {
                let added = edits.store.add(ids, to: collection.id, in: project.id)
                guard !added.isEmpty else { return }
                edits.toaster.show("已加入\(name)\(added.count) 张") {
                    edits.store.remove(added, from: collection.id, in: project.id)
                }
                onChange()
            }
        }
    }
}
#endif

/// 编辑照片… and the batch edits, for a grid's right-click menu (Mac), with their keys shown beside them.
struct MacEditMenuItems: View {
    let ids: [String]
    let edits: GridEdits
    let onEdit: (String) -> Void
    @ObservedObject private var clipboard = EditClipboard.shared

    var body: some View {
        Button("编辑照片…", systemImage: "slider.horizontal.3") { if let id = ids.first { onEdit(id) } }
            .keyboardShortcut("e", modifiers: [])
            .disabled(ids.count != 1)
        Divider()
        Button("拷贝调整", systemImage: "doc.on.doc") { edits.copy(ids) }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(!edits.canCopy(ids))
        Button(ids.count > 1 ? "粘贴调整（\(ids.count) 张）" : "粘贴调整", systemImage: "doc.on.clipboard") { edits.paste(ids) }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(clipboard.edits == nil)
        Button("自动调整", systemImage: "wand.and.stars") { edits.auto(ids) }
            .keyboardShortcut("e", modifiers: .command)
        Button("向左旋转 90°", systemImage: "rotate.left") { edits.rotate(ids) }
            .keyboardShortcut("r", modifiers: .command)
    }
}

#if targetEnvironment(macCatalyst)
/// Edit › Select All (⌘A) on the Mac: the menu takes ⌘A before any shortcut of ours and sends `selectAll:` to the view
/// with the keyboard. In the grid that is the arrow keys' view (`ArrowKeyView`), so the grid hands it this action while
/// its ⌘A is on. A view of its own holding the keyboard would cut the arrows off (they are key commands of that view).
struct MenuSelectAll: UIViewRepresentable {
    let active: Bool
    let action: () -> Void

    func makeUIView(context: Context) -> SelectAllView { SelectAllView() }

    func updateUIView(_ v: SelectAllView, context: Context) {
        v.action = action
        v.active = active
    }

    static func dismantleUIView(_ v: SelectAllView, coordinator: ()) { v.active = false }
}

final class SelectAllView: UIView {
    var action: (() -> Void)?
    var active = false { didSet { publish() } }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        publish()
    }

    private func publish() {
        if active && window != nil {
            ArrowKeyView.selectAll = { [weak self] in self?.action?() }
            ArrowKeyView.selectAllOwner = self
        } else if ArrowKeyView.selectAllOwner === self {
            ArrowKeyView.selectAll = nil
            ArrowKeyView.selectAllOwner = nil
        }
    }
}
#endif
