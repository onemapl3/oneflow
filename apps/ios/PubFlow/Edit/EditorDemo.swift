#if DEBUG
import SwiftUI
import UIKit

/// Debug builds only (`-pfRoute editor`): a contact sheet of the demo project's first photos over the project
/// screen, with the editor opened on the first photo. Lets the UI test check that saved edits reach the
/// thumbnails and the edited badge without depending on the project grid's layout.
enum EditorDemo {
    @MainActor
    static func present(pid: UUID, store: Store, library: PhotoLibrary) {
        if let path = ProcessInfo.processInfo.environment["PF_EDITOR_TARGET"],
           let item = PhotoFiles.shared.add([URL(fileURLWithPath: path)]).first {
            store.update(pid) { project in
                project.items.removeAll { $0.id == item.id }
                project.items.insert(item, at: 0)
            }
        }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        let host = UIHostingController(rootView: EditorDemoHost(pid: pid).environmentObject(store).environmentObject(library))
        host.modalPresentationStyle = .fullScreen
        top?.present(host, animated: false)
    }
}

struct EditorDemoHost: View {
    let pid: UUID
    @EnvironmentObject private var store: Store
    @State private var editing: EditTarget?
    @State private var opened = false

    var body: some View {
        let items = Array((store.project(pid)?.items ?? []).prefix(6))
        VStack(alignment: .leading, spacing: 12) {
            Text("编辑").font(.largeTitle.bold()).padding(.horizontal, 16)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
                    ZStack(alignment: .topTrailing) {
                        Button { editing = EditTarget(id: it.id) } label: {
                            ItemThumb(item: it, side: 330).aspectRatio(1, contentMode: .fit)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("thumb-\(i)")
                        if it.isEdited { EditedBadge().padding(5) }
                    }
                }
            }
            Spacer()
        }
        .padding(.top, 20)
        .background(Color(.systemBackground))
        .fullScreenCover(item: $editing) { e in PhotoEditor(pid: pid, id: e.id) }
        .task {
            guard !opened, let first = items.first else { return }
            opened = true
            try? await Task.sleep(for: .milliseconds(400))
            editing = EditTarget(id: first.id)
        }
    }
}
#endif
