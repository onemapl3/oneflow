import SwiftUI
import CoreGraphics

#if targetEnvironment(macCatalyst)
struct MacShell: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var library: PhotoLibrary
    @State private var choosingFolder = false
    @State private var choosingMedia = false
    @ObservedObject private var space = SpaceSync.shared

    private enum Side: Hashable {
        case home, project(UUID), collection(UUID, UUID), posts, settings
    }

    private var openProject: UUID? {
        for r in router.path {
            switch r {
            case .project(let p), .collection(let p, _): return p
            default: continue
            }
        }
        return nil
    }

    private var current: Side {
        switch router.tab {
        case .activity: return .posts
        case .settings: return .settings
        case .projects:
            for r in router.path.reversed() {
                if case .collection(let p, let c) = r { return .collection(p, c) }
                if case .project(let p) = r { return .project(p) }
            }
            return .home
        }
    }

    private func go(_ new: Side) {
        // A row picked again takes the page back to it: from a 发布稿 to its project, from a collection to the project.
        switch new {
        case .posts: router.tab = .activity
        case .settings: router.tab = .settings
        case .project(let p):
            router.tab = .projects
            if router.path != [.project(p)] { router.path = [.project(p)] }
        case .collection(let p, let c):
            if router.tab != .projects || router.path != [.project(p), .collection(p, c)] { router.open(p, c) }
        case .home:
            router.tab = .projects
            if !router.path.isEmpty { router.path = [] }
        }
    }

    /// A row of the sidebar. Not the list's own selection: that resets the page's stack when it changes, and the stack
    /// is where a project's collections and posts open.
    private func row(_ title: String, icon: String, _ side: Side, indent: CGFloat = 0, state: (words: String, color: Color)? = nil) -> some View {
        Button { go(side) } label: {
            HStack(spacing: 6) {
                // The name first, whole: two lines before it is cut. The state of another device's project is only a dot
                // at the end of the row (the words are its tooltip and its VoiceOver value), so it takes no room from the name.
                Label(title, systemImage: icon)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let state {
                    Circle()
                        .fill(state.color)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("状态")
                        .accessibilityValue(state.words)
                        .help(state.words)
                        .layoutPriority(1)
                }
            }
            .padding(.leading, indent)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(current == side ? Color.accentColor : Color.primary)
        .listRowBackground(current == side ? Color.primary.opacity(0.10) : Color.clear)
    }

    var body: some View {
        // The sidebar beside the pages, which are the phone's tabs with their bar hidden. The folder panel hangs on the
        // sidebar, not on the whole window: with it on the window the sheets of the pages did not find the app's objects.
        HStack(spacing: 0) {
            sidebar
                .frame(width: 230)
                // 文件 → 导入… of the menu bar: the same panels as the button below the sidebar.
                .onChange(of: router.menuAsk) { _, ask in
                    switch ask?.what {
                    case .importMedia: choosingMedia = true
                    case .importFolder: choosingFolder = true
                    default: break
                    }
                }
                .folderImporter(isPresented: $choosingFolder) { urls in
                    FileImport.add(urls, to: FileImport.target(router), store: store, router: router, toaster: toaster)
                }
                // A second panel on a view of its own: two file panels on one view, only one answers.
                .background {
                    Color.clear.mediaImporter(isPresented: $choosingMedia) { urls in
                        FileImport.add(urls, to: FileImport.target(router), store: store, router: router, toaster: toaster)
                    }
                }
            Divider()
            TabView(selection: $router.tab) {
                Tab("项目", systemImage: "photo.stack", value: AppTab.projects) {
                    NavigationStack(path: $router.path) {
                        ProjectsView().navigationDestination(for: Route.self) { $0.screen }
                            .toolbar(.hidden, for: .tabBar)
                    }
                }
                Tab("发布", systemImage: "paperplane", value: AppTab.activity) {
                    NavigationStack(path: $router.postsPath) {
                        PostsBoard(scope: .all).navigationDestination(for: Route.self) { $0.screen }
                            .toolbar(.hidden, for: .tabBar)
                    }
                }
                Tab("设置", systemImage: "gearshape", value: AppTab.settings) {
                    NavigationStack { SettingsView().toolbar(.hidden, for: .tabBar).macColumn(stays: true) }
                }
            }
        }
        .background { WindowTitle(title: pageName).frame(width: 0, height: 0).accessibilityHidden(true) }
    }

    /// The window's name: the sidebar's row that is lit (发布, 全部项目, the project, the collection, 设置).
    private var pageName: String {
        switch current {
        case .posts: return "发布"
        case .settings: return "设置"
        case .home: return "全部项目"
        case .project(let p): return store.project(p)?.name ?? "项目"
        case .collection(let p, let c): return store.project(p)?.collections.first { $0.id == c }?.name ?? "合集"
        }
    }

    private var sidebar: some View {
        List {
            Section {
                row("发布", icon: "paperplane", .posts)
            }
            Section("项目") {
                row("全部项目", icon: "square.grid.2x2", .home)
                ForEach(store.shownProjects) { p in
                    row(p.name, icon: "photo.stack", .project(p.id),
                        state: p.isRemote ? sideState(p) : nil)
                    if p.id == openProject {
                        ForEach(p.collections) { c in
                            row(c.name, icon: "rectangle.stack", .collection(p.id, c.id), indent: 18)
                        }
                    }
                }
            }
            Section {
                row("设置", icon: "gearshape", .settings)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            Menu {
                Button("选择照片或视频…", systemImage: "photo.on.rectangle") { choosingMedia = true }
                Button("选择文件夹…", systemImage: "folder") { choosingFolder = true }
            } label: {
                Label("导入照片或视频…", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .glassButton()
            .padding(10)
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private func sideState(_ p: Project) -> (words: String, color: Color)? {
        let pending = space.deferredPendingCount(for: p.id)
        let pendingSuffix = pending > 0 ? " · 有 \(pending) 项修改待同步" : ""
        switch space.originStatus(for: p) {
        case .local: return nil
        case .online(let name, _, _): return ("在 \(name) 上\(pendingSuffix)", pending > 0 ? PF.mark : PF.ok)
        case .volumeUnmounted(let name, let volume): return ("\(name) 在线，存储卡「\(volume)」未插\(pendingSuffix)", PF.mark)
        case .offline(let name, _, _): return ("\(name) 离线\(pending > 0 ? pendingSuffix : "，只读")", pending > 0 ? PF.mark : Color.secondary)
        case .serverUnreachable: return (Way.after("连不上") + pendingSuffix, pending > 0 ? PF.mark : Color.red)
        }
    }

}

private struct WindowTitle: UIViewRepresentable {
    let title: String

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ v: Probe, context: Context) {
        v.title = title
        DispatchQueue.main.async { [weak v] in v?.apply() }
    }

    final class Probe: UIView {
        var title = ""

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        func apply() {
            guard let scene = window?.windowScene else { return }
            scene.titlebar?.titleVisibility = .hidden
            if scene.title != title { scene.title = title }
        }
    }
}

/// The window opens large (most of the screen) the first time, and never smaller than a page needs.
enum MacWindow {
    private static var done = false

    /// Once the app is in front (a window of an app that is not active is not moved), the first time.
    @MainActor
    static func sizeWhenActive() {
        size()
        Task { @MainActor in
            for _ in 0..<3 {
                try? await Task.sleep(for: .seconds(1.5))
                size(retry: true)
            }
        }
        guard !done else { return }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard !done else { return }
                done = true
                size()
            }
        }
    }

    @MainActor
    static func size(retry: Bool = false) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        scene.sizeRestrictions?.minimumSize = CGSize(width: 1000, height: 680)
        let display = CGDisplayBounds(CGMainDisplayID()).size
        let screen = display.width > 0 ? display : scene.screen.bounds.size
        guard scene.windowBounds.width < screen.width * 0.7 / 0.77 else { return }
        let w = (screen.width * 0.8).rounded(), h = (screen.height * 0.82).rounded()
        scene.requestGeometryUpdate(.Mac(systemFrame: CGRect(x: ((screen.width - w) / 2).rounded(), y: ((screen.height - h) / 2).rounded(), width: w, height: h))) { error in
        }
    }
}
#endif
