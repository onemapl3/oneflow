import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Photos and folders put into OneFlow from the Mac's disk (dragged in, or chosen with 选择文件夹…): added by reference
/// (`PhotoFiles`), never copied and never put into the Photos app.
@MainActor
enum FileImport {
    /// Where dropped or chosen files go: a new project, or the project (and collection) that is open.
    struct Target {
        var pid: UUID?
        var cid: UUID?
    }

    /// What is open now: the project page, or a collection of it, tells where a drop goes.
    static func target(_ router: Router) -> Target {
        guard router.tab == .projects else { return Target() }
        for r in router.path.reversed() {
            switch r {
            // Another device's project (跨设备项目) takes its photos on that device only: what is dropped makes one here.
            case .collection(let p, _) where AppObjects.store?.project(p)?.isRemote == true: return Target()
            case .project(let p) where AppObjects.store?.project(p)?.isRemote == true: return Target()
            case .collection(let p, let c): return Target(pid: p, cid: c)
            case .project(let p): return Target(pid: p)
            default: continue
            }
        }
        return Target()
    }

    /// Puts the pictures in `urls` (files, or folders searched all the way down) into the project in `target`, or into a
    /// new project named after the folder. Runs scanning off the main thread so large folders (e.g. 2700+ SD card photos)
    /// open immediately without freezing the UI, and keeps security-scoped folder access active for subsequent reads.
    static func add(_ urls: [URL], to target: Target, store: Store, router: Router, toaster: Toaster) {
        PhotoFiles.shared.retainAccess(urls)
        Task {
            let scanned = await Task.detached(priority: .userInitiated) {
                PhotoFiles.scanPictures(in: urls)
            }.value
            guard !scanned.isEmpty else {
                toaster.show("没有找到照片或视频（支持 JPEG、PNG、HEIC、TIFF、常见 RAW，以及 MOV、MP4）")
                return
            }
            let items = await Task.detached(priority: .userInitiated) {
                PhotoFiles.shared.addScanned(scanned, roots: urls)
            }.value
            let unreadable = scanned.count - items.count
            guard !items.isEmpty else {
                toaster.show("\(unreadable) 个无法读取")
                return
            }
            let needsEnrich = items.filter { $0.w == 0 || $0.h == 0 }.map(\.id)
            if let pid = target.pid, store.project(pid) != nil {
                let before = Set(store.project(pid)?.items.map(\.id) ?? [])
                store.addItems(items, to: pid)
                if !needsEnrich.isEmpty { PhotoFiles.shared.enrich(projectID: pid, ids: needsEnrich, store: store) }
                let fresh = items.filter { !before.contains($0.id) }
                var parts: [String] = []
                if let cid = target.cid {
                    let n = store.add(items.map(\.id), to: cid, in: pid).count
                    parts.append(n > 0 ? "已添加 \(n) 张" : "所选照片已在合集中")
                } else {
                    parts.append(fresh.isEmpty ? "所选照片已在项目中" : "已添加 \(fresh.count) 张")
                    if items.count > fresh.count, !fresh.isEmpty { parts.append("\(items.count - fresh.count) 张已在项目中") }
                }
                if unreadable > 0 { parts.append("\(unreadable) 张无法读取") }
                toaster.show(parts.joined(separator: "，"))
                // One video added by itself: straight to what to do with it, as on the phone.
                if items.count == 1, items[0].isVideo, !fresh.isEmpty { router.offerVideo = items[0].id }
                return
            }
            let sorted = items.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
            let pid = store.createProject(name: name(for: urls, items: sorted), items: sorted)
            router.tab = .projects
            router.path = [.project(pid)]
            if !needsEnrich.isEmpty { PhotoFiles.shared.enrich(projectID: pid, ids: needsEnrich, store: store) }
            if items.count == 1, items[0].isVideo { router.offerVideo = items[0].id }
            toaster.show("已建立项目，\(items.count) 张" + (unreadable > 0 ? "，\(unreadable) 张无法读取" : ""))
        }
    }

    /// Files chosen for a 发布稿 (新建 → 图文 / 视频, 选图, a cover, a 文章's photos): taken by reference, in the order
    /// chosen. Says what could not be read; nil when nothing could.
    static func items(_ urls: [URL], videos: Bool = false, toaster: Toaster) -> [PItem]? {
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let wanted = urls.filter { PhotoFiles.isVideoFile($0) == videos && PhotoFiles.allExtensions.contains($0.pathExtension.lowercased()) }
        let items = PhotoFiles.shared.add(wanted)
        let left = urls.count - items.count
        if items.isEmpty {
            toaster.show(videos ? "这个视频读不到（支持 MOV、MP4）" : "这些图片读不到（支持 JPEG、PNG、HEIC、TIFF、常见 RAW）")
            return nil
        }
        if left > 0 { toaster.show("有 \(left) 个文件读不到，已跳过") }
        return items
    }

    /// A folder gives its name to the project; otherwise the days the photos were taken on.
    static func name(for urls: [URL], items: [PItem]) -> String {
        if urls.count == 1, (try? urls[0].resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            return urls[0].lastPathComponent
        }
        let dates = items.compactMap(\.date)
        guard let a = dates.min(), let b = dates.max() else { return "新项目" }
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return Calendar.current.isDate(a, inSameDayAs: b) ? f.string(from: a) : f.string(from: a) + "–" + f.string(from: b)
    }
}

extension View {
    func filePanel(isPresented: Binding<Bool>, types: [UTType], multiple: Bool = false,
                   perform: @escaping ([URL]) -> Void) -> some View {
        #if targetEnvironment(macCatalyst)
        onChange(of: isPresented.wrappedValue) { _, on in
            guard on else { return }
            isPresented.wrappedValue = false
            MacFilePanel.show(types: types, multiple: multiple, perform: perform)
        }
        #else
        fileImporter(isPresented: isPresented, allowedContentTypes: types, allowsMultipleSelection: multiple) { result in
            if case .success(let urls) = result, !urls.isEmpty { perform(urls) }
        }
        #endif
    }

    /// 选择文件夹…: folders only (a panel that also takes pictures does not let a folder be chosen).
    func folderImporter(isPresented: Binding<Bool>, perform: @escaping ([URL]) -> Void) -> some View {
        filePanel(isPresented: isPresented, types: [.folder], multiple: true, perform: perform)
    }

    /// 选择文件…: pictures (several, or one) or one video, for a 发布稿 on the Mac.
    func fileChooser(isPresented: Binding<Bool>, videos: Bool = false, multiple: Bool = true, perform: @escaping ([URL]) -> Void) -> some View {
        filePanel(isPresented: isPresented, types: videos ? [.movie] : [.image], multiple: multiple && !videos, perform: perform)
    }

    /// 导出到文件夹…: the one folder pictures are written into.
    func folderChooser(isPresented: Binding<Bool>, perform: @escaping (URL) -> Void) -> some View {
        filePanel(isPresented: isPresented, types: [.folder]) { urls in
            if let u = urls.first { perform(u) }
        }
    }

    /// 选择照片或视频…: pictures and videos, several at once.
    func mediaImporter(isPresented: Binding<Bool>, perform: @escaping ([URL]) -> Void) -> some View {
        filePanel(isPresented: isPresented, types: [.image, .movie], multiple: true, perform: perform)
    }
}

#if targetEnvironment(macCatalyst)
/// The Mac's file panel, put up over whatever is in front of the window (a page, the viewer, a sheet), whatever page asked.
@MainActor
enum MacFilePanel {
    /// The panel's delegate, held while the panel is up (the picker keeps only a weak one).
    private static var open: Answer?

    static func show(types: [UTType], multiple: Bool, perform: @escaping ([URL]) -> Void) {
        guard open == nil, let top = front() else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        picker.allowsMultipleSelection = multiple
        let answer = Answer(perform: perform)
        picker.delegate = answer
        open = answer
        top.present(picker, animated: true)
    }

    /// The controller in front in the key window: the last one presented that is not on its way out.
    private static func front() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.sorted { a, _ in a.activationState == .foregroundActive }.flatMap(\.windows)
        var top = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    private final class Answer: NSObject, UIDocumentPickerDelegate {
        let perform: ([URL]) -> Void
        init(perform: @escaping ([URL]) -> Void) { self.perform = perform }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            MacFilePanel.open = nil
            if !urls.isEmpty { perform(urls) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            MacFilePanel.open = nil
        }
    }
}
#endif

/// Both file panels (照片或视频, 文件夹) for one page, with what to do with what was chosen. One modifier, so a page's
/// body stays small for the compiler.
struct FileChoosers: ViewModifier {
    @Binding var media: Bool
    @Binding var folder: Bool
    let perform: ([URL]) -> Void

    func body(content: Content) -> some View {
        content
            .folderImporter(isPresented: $folder, perform: perform)
            .background { Color.clear.mediaImporter(isPresented: $media, perform: perform) }
    }
}

/// Files dragged in from the Finder (按文件引用), taken by the whole window. SwiftUI's own drop modifiers did not answer a
/// drag from the Finder over the Mac version's window (no highlight, no drop), so the window itself takes a UIKit drop:
/// file items (`public.file-url`), a folder or pictures or a video.
struct FileDrop: ViewModifier {
    let perform: ([URL]) -> Void
    @State private var over = false

    func body(content: Content) -> some View {
        content
            .background(WindowDrop(over: $over, perform: perform).allowsHitTesting(false))
            .overlay {
                if over {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                        .background(Color.accentColor.opacity(0.06))
                        .overlay { Label("松开以导入", systemImage: "square.and.arrow.down").font(.title3.weight(.medium)) }
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
    }
}

private struct WindowDrop: UIViewRepresentable {
    @Binding var over: Bool
    let perform: ([URL]) -> Void

    func makeUIView(context: Context) -> DropAnchor {
        let v = DropAnchor()
        v.coordinator = context.coordinator
        return v
    }

    func updateUIView(_ view: DropAnchor, context: Context) {
        context.coordinator.perform = perform
        context.coordinator.setOver = { over in DispatchQueue.main.async { self.over = over } }
    }

    func makeCoordinator() -> Coordinator { Coordinator(perform: perform) }

    final class DropAnchor: UIView {
        var coordinator: Coordinator?
        private weak var host: UIView?
        private var interaction: UIDropInteraction?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let i = interaction { host?.removeInteraction(i) }
            interaction = nil
            guard let window, let coordinator else { return }
            // The window's content view (the whole hosted hierarchy), not the UIWindow itself.
            let target: UIView = window.rootViewController?.view ?? window
            let i = UIDropInteraction(delegate: coordinator)
            target.addInteraction(i)
            host = target
            interaction = i
            DropLog.write("drop interaction on \(type(of: target))")
        }
    }

    final class Coordinator: NSObject, UIDropInteractionDelegate {
        var perform: ([URL]) -> Void
        var setOver: (Bool) -> Void = { _ in }

        init(perform: @escaping ([URL]) -> Void) { self.perform = perform }

        /// What the Finder puts on a drag of a file or a folder: the item itself (`public.item`, e.g. `public.folder`,
        /// `public.jpeg`), not a `public.file-url`. Read in place, where the file is.
        private func canTake(_ p: NSItemProvider) -> Bool {
            p.hasItemConformingToTypeIdentifier(UTType.item.identifier) || p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }

        func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
            DropLog.write("canHandle \(session.items.count) items: \(session.items.map { $0.itemProvider.registeredTypeIdentifiers })")
            // Not a photo dragged out of OneFlow's own grid (to the Finder) and let go over the window.
            return session.localDragSession == nil && session.items.contains { canTake($0.itemProvider) }
        }

        func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) { DropLog.write("enter"); setOver(true) }
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) { setOver(false) }
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) { setOver(false) }

        func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
            UIDropProposal(operation: .copy)
        }

        func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
            DropLog.write("performDrop")
            setOver(false)
            let box = DropBox()
            let group = DispatchGroup()
            for item in session.items where canTake(item.itemProvider) {
                let provider = item.itemProvider
                group.enter()
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { loaded, _ in
                        if let d = loaded as? Data, let u = URL(dataRepresentation: d, relativeTo: nil) { box.add(u) }
                        else if let u = loaded as? URL { box.add(u) }
                        group.leave()
                    }
                } else if let type = provider.registeredTypeIdentifiers.first {
                    // The URL is the file itself when it is read in place; the copy a drag may make of it is not taken.
                    provider.loadInPlaceFileRepresentation(forTypeIdentifier: type) { url, inPlace, error in
                        DropLog.write("in place: \(String(describing: url?.path)) inPlace=\(inPlace) error=\(String(describing: error))")
                        if let url, inPlace { box.add(url) }
                        group.leave()
                    }
                } else {
                    group.leave()
                }
            }
            let go = perform
            group.notify(queue: .main) {
                let urls = box.urls
                DropLog.write("urls \(urls.map(\.path))")
                if !urls.isEmpty { Task { @MainActor in go(urls) } }
            }
        }
    }
}

private final class DropBox: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [URL] = []
    func add(_ u: URL) { lock.lock(); list.append(u); lock.unlock() }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return list }
}

enum DropLog {
    static func write(_ s: String) {
        #if DEBUG
        let u = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("drop.log")
        let line = (s + "\n").data(using: .utf8)!
        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(line); try? h.close() } else { try? line.write(to: u) }
        #endif
    }
}
