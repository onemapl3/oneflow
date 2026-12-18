import SwiftUI

enum Route: Hashable {
    case project(UUID)
    case collection(UUID, UUID)
    case post(UUID, UUID)
    /// The 发布稿 of a project, or of one of its collections.
    case posts(UUID, UUID?)

    @MainActor @ViewBuilder
    var screen: some View {
        switch self {
        // A project's page keeps what was picked and filtered on it: another project, opened from the Mac's sidebar in
        // its place, is a page of its own.
        case .project(let pid): ProjectView(pid: pid).id(pid)
        case .collection(let pid, let cid): CollectionView(pid: pid, cid: cid).id(cid)
        case .post(let pid, let id):
            if AppObjects.store?.project(pid)?.draft(of: id)?.isArticle == true { ArticleView(pid: pid, id: id) } else { PostView(pid: pid, id: id) }
        case .posts(let pid, let cid): PostsBoard(scope: cid.map { .collection(pid, $0) } ?? .project(pid))
        }
    }
}

enum AppTab: Hashable {
    case projects, activity, settings
}

/// A command of the Mac's menu bar, numbered so the same one asked twice is seen twice.
struct MenuAsk: Equatable {
    enum What { case importMedia, importFolder, export }
    let what: What
    let n: Int
}

@MainActor
final class Router: ObservableObject {
    @Published var tab: AppTab = .activity
    /// 项目's pages.
    @Published var path: [Route] = []
    /// 发布's pages: a 发布稿 opened from the list or just made with 新建.
    @Published var postsPath: [Route] = []
    /// 添加发布机, over whatever is open (from 设置 → 发布机, or a pairing link).
    @Published var pairing: PairStart?
    /// One 发布机's page open in 设置 (`Machine.Spot.id`).
    @Published var publisherPage: String?
    @Published var postsOpen = 0
    /// What turned out to need the person while the app was away, as a count for the corner mark (not a toast over the page).
    @Published var publishNews = 0
    /// The first time OneFlow opens, in a build with the official relay: 通过 Apple 登录 or 跳过 (`Welcome`).
    @Published var welcome = false
    @Published var routeGuide = false
    /// Opened from a post a 发布机 did not come for: the reasons, shown at the top of the guide (cleared when it closes).
    var guideNote: RouteGuideNote?
    /// The first 发布机 was just paired and nothing is chosen yet: the guide opens once the pairing page is closed.
    var guidePending = false
    /// A project just made of one video: its page opens 用这个视频发 for it, once.
    var offerVideo: String?
    #if PUBFLOW_TESTING
    /// Test package only: the post whose 试运行 starts by itself once its page and sheet are up (`rehearse(_:in:)`).
    var rehearsal: UUID?
    #endif
    /// The Mac's menu bar (文件 → 导入…, 导出…): what was asked, for the page in front to do (`MenuAsk`).
    @Published var menuAsk: MenuAsk?

    /// Only for a moment: a page under the one in front (a project under its collection) is not drawn while it is
    /// covered, and would see the ask when it is shown again, long after.
    func ask(_ what: MenuAsk.What) {
        let n = (menuAsk?.n ?? 0) + 1
        menuAsk = MenuAsk(what: what, n: n)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            if self?.menuAsk?.n == n { self?.menuAsk = nil }
        }
    }
    /// Adding a device to the user's Cross-Device Space via invite QR (`oneflow://space?c=...&r=...`).
    @Published var spaceInviteURL: URL?

    #if PUBFLOW_TESTING
    func rehearse(_ url: URL, in store: Store) -> Bool {
        guard url.scheme == "oneflow", url.host == "rehearse",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let platform = query.first(where: { $0.name == "platform" })?.value.flatMap(Platform.init(rawValue:)) else { return false }
        let title = query.first { $0.name == "title" }?.value
        // On a cold start the link comes before the projects are read: looked for over the first few seconds. 朋友圈 has no
        // title field: its title is the start of the body.
        Task {
            for _ in 0..<20 {
                // A post already rehearsed is locked (`frozen`): its copy (更多 → 创建副本), same caption, is the one run.
                let matches = store.projects.flatMap { p in
                    p.posts.filter { post in post.platform == platform && title.map { (post.caption.title + "\n" + post.caption.body).contains($0) } != false }
                        .map { (p.id, $0) }
                }
                if let (pid, post) = matches.first(where: { $0.1.frozen != true }) ?? matches.first {
                    rehearsal = post.id
                    open(pid, post: post)
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        return true
    }
    #endif

    /// The Mac's QR code read by the system camera (`oneflow://pair?c=…`): 设置 → 发布机 with the code filled in. It pairs
    /// only once 配对 is pressed.
    func open(_ link: PairLink) {
        tab = .settings
        pairing = PairStart(link: link)
    }

    /// 设置, on the page of the 发布机 a post went to (the one leading when it is not paired here any more).
    func openPublisher(_ id: String?) {
        tab = .settings
        // A 自建服务器 line to an iPad is that iPad.
        let p = id.flatMap(PublisherBook.shared.publisher)
        publisherPage = p?.twin ?? p?.id ?? DeviceTarget.current
    }

    func open(_ pid: UUID, _ cid: UUID) {
        tab = .projects
        path = [.project(pid), .collection(pid, cid)]
    }

    /// A post, with its project and collection behind it so 返回 goes where you expect; one of 发布 → 新建 (no project of
    /// its own) on 发布.
    func open(_ pid: UUID, post: Post) {
        if AppObjects.store?.project(pid)?.inbox == true {
            tab = .activity
            postsPath = [.post(pid, post.id)]
            return
        }
        tab = .projects
        path = [.project(pid)]
        if let cid = post.cid { path.append(.collection(pid, cid)) }
        path.append(.post(pid, post.id))
    }
}

@main
struct PubFlowApp: App {
    @StateObject private var store = Store()
    @StateObject private var library = PhotoLibrary()
    @StateObject private var router = Router()
    @StateObject private var toaster = Toaster()
    @Environment(\.scenePhase) private var scenePhase
    // The silent pushes of 设置 → iCloud 同步 (Sync/CloudAppDelegate.swift).
    @UIApplicationDelegateAdaptor(CloudAppDelegate.self) private var cloudDelegate

    init() { ModelSettingsFromMac.keep() }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if AudioMeter.check { AudioCheckView() } else if ExportCheck.on { ExportCheckView() } else { root }
            #else
            root
            #endif
        }
        #if targetEnvironment(macCatalyst)
        .commands { FileCommands(router: router) }
        #endif
    }

    private var root: some View {
            RootView()
                .environmentObject(store)
                .environmentObject(library)
                .environmentObject(router)
                .environmentObject(toaster)
                .onAppear {
                    AppObjects.store = store
                    AppObjects.library = library
                    AppObjects.router = router
                    AppObjects.toaster = toaster
                    AppPresence.start()
                    BackgroundUploader.shared.resumePendingIfNeeded()
                    OnDevicePublisher.bindAccounts()
                    #if PUBFLOW_TESTING
                    if ProcessInfo.processInfo.arguments.contains("-pfDDICheck") { Task { await DiskImage.check() } }
                    ModelProxy.installIfAsked()
                    #endif
                    // iCloud 同步, when it is on: the account is asked, 发布机 are found, a 发布机 takes its jobs.
                    if !ProcessInfo.processInfo.arguments.contains("-pfScratchStore") {
                        Task { await CloudSync.shared.start() }
                    }
                    // Cross-Device Projects Space: sync remote projects & share local projects when enabled.
                    SpaceSync.shared.start(store: store)
                    SpaceOriginService.shared.configure(store: store, library: library)
                    #if targetEnvironment(macCatalyst)
                    MacMenuBar.shared.installIfNeeded()
                    // 登录时打开, on by default: from login on the Mac is in the Space without anyone opening it.
                    MacLoginItem.shared.onLaunch()
                    #endif
                    #if DEBUG || PUBFLOW_TESTING
                    DeviceConsole.startIfAsked()
                    #endif
                    #if DEBUG
                    FrameMeter.start()
                    AppRecorder.start()
                    HangMeter.start()
                    #endif
                }
                .task(id: scenePhase == .active && (!store.activeRecords.isEmpty || !store.unsettledRecords.isEmpty)) {
                    if scenePhase == .active { await StatusSync.follow(store) }
                }
                .modifier(PublisherStandbyCover())
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        store.flush()
                        SpaceOriginService.shared.setForeground(false)
                    }
                    if phase == .active {
                        ModelSettingsFromMac.pickUp()
                        SpaceOriginService.shared.setForeground(true)
                        SpaceSync.shared.wake()
                        if !ProcessInfo.processInfo.arguments.contains("-pfScratchStore") {
                            Task {
                                await MarkInbox.importPending(store: store, toaster: toaster)
                                await PublisherBook.shared.upgradeIfNeeded()
                                let news = await StatusSync.refreshAll(store)
                                if !news.isEmpty { router.publishNews = news.count }
                                await Machine.shared.refresh()
                                CloudSync.shared.wake()
                            }
                        }
                    }
                }
    }
}

/// What saving stopped this run means to the person using the app (`Store.blocked`).
struct SaveBlockedBar: View {
    let block: Store.SaveBlock

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.orange)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("save-blocked")
    }

    private var text: String {
        switch block {
        case .unreadable: return "数据没能读入，这次的修改不会保存，发布已暂停。请重新打开 App。"
        case .upgrade: return "发布稿没能安全升级，这次的修改不会保存，发布已暂停。"
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster

    var body: some View {
        shell
            .safeAreaInset(edge: .top, spacing: 0) {
                if let b = store.blocked { SaveBlockedBar(block: b) }
            }
            .overlay(alignment: .bottom) { ToastView() }
            .sheet(item: $router.pairing) { PairingSheet(start: $0) }
            .sheet(isPresented: $router.routeGuide) {
                if OfficialRelay.offered { TransportSheet().environmentObject(router) } else { RouteGuideView() }
            }
            .welcomePage(isPresented: $router.welcome)
            // The first 发布机 paired with nothing chosen for when it is not on the same Wi-Fi network (`CloudSync` sees it
            // paired while the pairing page is open): the guide, once that page is closed, never over it.
            .onChange(of: router.pairing == nil) { _, closed in
                guard closed, router.guidePending else { return }
                router.guidePending = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { router.routeGuide = true }
            }
            .onOpenURL { url in
                #if PUBFLOW_TESTING
                if router.rehearse(url, in: store) { return }
                #endif
                // A folder or pictures opened with OneFlow (dragged onto its icon, 打开方式): added where they are.
                if url.isFileURL {
                    FileImport.add([url], to: FileImport.target(router), store: store, router: router, toaster: toaster)
                } else if url.scheme?.lowercased() == "oneflow", url.host?.lowercased() == "space" {
                    router.tab = .settings
                    router.spaceInviteURL = url
                } else if let link = PairLink(url) { router.open(link) }
            }
            // Photos or folders dragged in from the Finder go into the project that is open, or a new one (按文件引用).
            .modifier(FileDrop { urls in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return }
                FileImport.add(files, to: FileImport.target(router), store: store, router: router, toaster: toaster)
            })
            .task {
                // First, before anything that waits on the network. The signature before anything changes whether this
                // device counts as in use (`mendSkipOnPublisher` changes the way).
                store.settleSignature(inUse: Welcome.inUse(store))
                #if DEBUG
                DemoSeed.nameSignature(store)
                #endif
                Welcome.mendSkipOnPublisher()
                if Welcome.due(store) { router.welcome = true }
                let scratch = ProcessInfo.processInfo.arguments.contains("-pfScratchStore")
                #if targetEnvironment(macCatalyst)
                MacWindow.sizeWhenActive()
                // This Mac as the web 发布机, when it was left on (Settings → 这台 Mac 当发布机).
                if !scratch { MacWorker.shared.resume() }
                #endif
                if !scratch {
                    await MarkInbox.importPending(store: store, toaster: toaster)  // a cold start does not change scenePhase
                    await PublisherBook.shared.upgradeIfNeeded()
                    let news = await StatusSync.refreshAll(store)
                    if !news.isEmpty { router.publishNews = news.count }
                }
                #if DEBUG
                await DemoSeed.run(store: store, library: library, router: router)
                #endif
            }
    }

    @ViewBuilder
    private var shell: some View {
        #if targetEnvironment(macCatalyst)
        MacShell()
        #else
        phoneTabs
        #endif
    }

    private var phoneTabs: some View {
        TabView(selection: $router.tab) {
            Tab("项目", systemImage: "photo.stack", value: AppTab.projects) {
                NavigationStack(path: $router.path) {
                    ProjectsView()
                        .navigationDestination(for: Route.self) { $0.screen }
                }
            }
            // Every 发布稿, 新建 at the top; a post opens right here.
            Tab("发布", systemImage: "paperplane", value: AppTab.activity) {
                NavigationStack(path: $router.postsPath) {
                    PostsBoard(scope: .all)
                        .navigationDestination(for: Route.self) { $0.screen }
                }
            }
            Tab("设置", systemImage: "gearshape", value: AppTab.settings) {
                NavigationStack { SettingsView() }
            }
        }
        .tabBarShrinksOnScroll()
        .overlay(alignment: .bottomTrailing) {
            PublishingBadge()
                .padding(.trailing, 16)
                .padding(.bottom, UIDevice.current.userInterfaceIdiom == .pad ? 24 : 72)
        }
    }
}

#if targetEnvironment(macCatalyst)
struct FileCommands: Commands {
    @ObservedObject var router: Router

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Divider()
            Button("导入照片或视频…") { router.ask(.importMedia) }
                .keyboardShortcut("i", modifiers: [.command, .shift])
            Button("导入文件夹…") { router.ask(.importFolder) }
                .keyboardShortcut("i", modifiers: [.command, .shift, .option])
            Divider()
            Button("导出到文件夹…") { router.ask(.export) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(router.tab != .projects || router.path.isEmpty)
        }
    }
}
#endif
