import SwiftUI
import UIKit

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}

/// System look: SF fonts, semantic colors, the accent color from the asset catalog, Liquid Glass for controls.
enum PF {
    static let fill = Color(.secondarySystemFill)
    static let card = Color(.secondarySystemBackground)
    static let cardRadius: CGFloat = 26
    /// Covers and thumbnails in lists (project covers, album and collection covers).
    static let thumbRadius: CGFloat = 8
    /// 旗标 and 星级 once given.
    static let mark = Color(hex: 0xE8A63A)
    static let track = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.898, green: 0.333, blue: 0.173, alpha: 1)
                                                                     : UIColor(red: 0.827, green: 0.263, blue: 0.125, alpha: 1) })
    static let ok = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.62, green: 0.71, blue: 0.67, alpha: 1)
                                                                  : UIColor(red: 0.37, green: 0.48, blue: 0.44, alpha: 1) })
}

extension View {
    func tabTitle() -> some View { toolbarTitleDisplayMode(.inlineLarge) }

    @ViewBuilder func macListMargins(largeTitle: Bool, actions: Bool) -> some View {
        #if targetEnvironment(macCatalyst)
        modifier(ListBarMargins(largeTitle: largeTitle, actions: actions))
        #else
        self
        #endif
    }

    /// On the Mac, a preview of what is read on a phone (a 公众号 article, a note) is a phone's width, not the window's.
    @ViewBuilder func macPhoneWidth() -> some View {
        if Dev.isMac { frame(maxWidth: PF.macPhone) } else { self }
    }

    @ViewBuilder func macColumn(_ max: CGFloat = PF.macReadable, stays: Bool = false) -> some View {
        #if targetEnvironment(macCatalyst)
        background { ColumnBar(max: max, stays: stays).frame(width: 0, height: 0).accessibilityHidden(true) }
        #else
        self
        #endif
    }

    @ViewBuilder func macSheetFit() -> some View {
        #if targetEnvironment(macCatalyst)
        modifier(SheetFit())
        #else
        self
        #endif
    }

    /// On the Mac a sheet to pick from many (选图) is most of the window, not the system's small form sheet, which showed
    /// two rows of photos at a time on a window three times as wide.
    @ViewBuilder func macSheetLarge() -> some View {
        #if targetEnvironment(macCatalyst)
        presentationSizing(SheetLarge())
        #else
        self
        #endif
    }
}

#if targetEnvironment(macCatalyst)
private struct ListBarMargins: ViewModifier {
    let largeTitle: Bool
    let actions: Bool
    @State private var leading: CGFloat?
    @State private var trailing: CGFloat?

    func body(content: Content) -> some View {
        content
            .contentMargins(.leading, leading, for: .scrollContent)
            .contentMargins(.trailing, trailing, for: .scrollContent)
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets in
                if largeTitle, #unavailable(macCatalyst 27) { leading = insets.leading + 10 }
                if actions { trailing = insets.trailing + 14 }
            }
    }
}

/// The list's height, measured, set as the sheet's own controller's `preferredContentSize`.
private struct SheetFit: ViewModifier {
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height + $0.contentInsets.top + $0.contentInsets.bottom } action: { _, h in
                height = h.rounded(.up)
            }
            .background { SheetHeight(height: height).frame(width: 0, height: 0).accessibilityHidden(true) }
    }
}

private struct SheetHeight: UIViewControllerRepresentable {
    let height: CGFloat

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ vc: UIViewController, context: Context) {
        guard height > 0 else { return }
        DispatchQueue.main.async {
            // The sheet's own controller: the top of this one's parents, the one presented.
            var sheet = vc
            while let p = sheet.parent { sheet = p }
            guard let under = sheet.presentingViewController else { return }
            // Never past the window (a 发布 of six platforms): the list scrolls instead, 发布 stays in sight.
            let most = (under.view.window?.bounds.height ?? .infinity) - 80
            let size = CGSize(width: sheet.view.bounds.width, height: min(height, most))
            if sheet.preferredContentSize != size { sheet.preferredContentSize = size }
        }
    }
}

/// Most of the window under it: up to 1100 wide, 80 short of its height. On the Mac a sheet is a window of its own, sized
/// as it opens from its `presentationSizing` (a `preferredContentSize` set later was put back to the form's at once).
private struct SheetLarge: PresentationSizing {
    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        // The window it opens over: the scene's largest, the sheet's own being smaller.
        let under = MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }?.windows
                .map(\.bounds.size).max { $0.width * $0.height < $1.width * $1.height }
        }
        guard let under else { return FormPresentationSizing.form.proposedSize(for: root, context: context) }
        return ProposedViewSize(width: min(under.width - 160, 1100), height: under.height - 80)
    }
}
#endif

#if targetEnvironment(macCatalyst)
private struct ColumnBar: UIViewControllerRepresentable {
    let max: CGFloat
    let stays: Bool

    func makeUIViewController(context: Context) -> Holder { Holder() }

    func updateUIViewController(_ h: Holder, context: Context) {
        h.max = max
        h.stays = stays
        h.fit()
    }

    final class Holder: UIViewController {
        var max: CGFloat = 0
        var stays = false
        private var on = false

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            on = true
            fit()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard !stays else { return }
            on = false
            // Given back only if the page coming has not taken the column already.
            guard let nav = navigationController, let w = SizeWatch.of(nav), w.owner === self else { return }
            w.owner = nil
            nav.additionalSafeAreaInsets = .zero
        }

        func fit() {
            guard on || stays, let nav = navigationController else { return }
            let w = SizeWatch.of(nav) ?? SizeWatch.add(to: nav)
            w.owner = self
            let side = Swift.max(0, ((nav.view.bounds.width - max) / 2).rounded())
            let inset = UIEdgeInsets(top: 0, left: side, bottom: 0, right: side)
            if nav.additionalSafeAreaInsets != inset { nav.additionalSafeAreaInsets = inset }
        }
    }

    /// Behind a navigation controller's pages: tells the page whose column it has when the window is made wider or
    /// narrower, that page on top or not (设置's pages over its first).
    final class SizeWatch: UIView {
        weak var owner: Holder?
        private var width: CGFloat = 0

        static func of(_ nav: UINavigationController) -> SizeWatch? {
            nav.view.subviews.lazy.compactMap { $0 as? SizeWatch }.first
        }

        static func add(to nav: UINavigationController) -> SizeWatch {
            let w = SizeWatch(frame: nav.view.bounds)
            w.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            w.isUserInteractionEnabled = false
            w.accessibilityElementsHidden = true
            nav.view.insertSubview(w, at: 0)
            return w
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width != width else { return }
            width = bounds.width
            DispatchQueue.main.async { [weak self] in self?.owner?.fit() }
        }
    }
}
#endif

extension PF {
    /// The Mac's reading column (UI-SPEC §15): forms, lists, 设置.
    static let macReadable: CGFloat = 720
    /// The Mac's 发布 cards: a little wider than a form, for a row of thumbnails and the platforms' state.
    static let macList: CGFloat = 860
    /// The Mac's writing column (写文章): about 40 characters a line at the body's size.
    static let macWriting: CGFloat = 680
    /// The settings column beside a large preview or the text on the Mac (发布稿, 写文章, 样式).
    static let macSide: CGFloat = 400
    /// A phone's width, for previews of what is read on one.
    static let macPhone: CGFloat = 430
}

struct BrandToggle<Label: View>: View {
    let isOn: Binding<Bool>
    let label: Label

    init(isOn: Binding<Bool>, @ViewBuilder label: () -> Label) {
        self.isOn = isOn
        self.label = label()
    }

    init(_ title: String, isOn: Binding<Bool>) where Label == Text {
        self.isOn = isOn
        self.label = Text(title)
    }

    var body: some View {
        Toggle(isOn: isOn) { label }.tint(PF.track)
    }
}

/// A settings row whose full area activates its switch, including when tapped by accessibility label.
struct RowSwitch<Label: View>: View {
    let title: String
    @Binding var isOn: Bool
    @ViewBuilder let label: Label

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack {
                label
                Spacer()
                BrandToggle(title, isOn: .constant(isOn))
                    .labelsHidden().allowsHitTesting(false).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "开启" : "关闭")
    }
}

@MainActor
enum AppObjects {
    static var store: Store?
    static var library: PhotoLibrary?
    static var router: Router?
    static var toaster: Toaster?
}

struct AppEnv: ViewModifier {
    func body(content: Content) -> some View {
        if let s = AppObjects.store, let l = AppObjects.library, let r = AppObjects.router, let t = AppObjects.toaster {
            content.environmentObject(s).environmentObject(l).environmentObject(r).environmentObject(t)
        } else {
            content
        }
    }
}

extension View {
    func appEnv() -> some View { modifier(AppEnv()) }
}

/// What the device running the app is called in the words said to the person (the Mac version is the same app).
enum Dev {
    static var isMac: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }
    /// What this device is called when a run on it speaks of it (the on-device publisher): iPad or iPhone.
    static var model: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
    /// The same as a 发布机's kind, for the phones that pair with it: "ipad" or "iphone".
    static var kind: String { UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone" }
    #if targetEnvironment(macCatalyst)
    static let this = "这台 Mac"
    static let bare = "Mac"
    static let leave = "可关闭窗口"
    #else
    static let this = "这台手机"
    static let bare = "手机"
    static let leave = "手机可锁屏"
    #endif
    /// 「这台 iPhone」「这台 iPad」「这台 Mac」: where a post goes out from, said with the device it is.
    static var thisModel: String { isMac ? "这台 Mac" : "这台 " + model }
    static var keepStill: String { "在\(thisModel)上发：保持解锁，发完前尽量别碰\(model)；碰了会暂停，回到 OneFlow 接着发。" }
}

enum Build {
    #if PUBFLOW_TESTING
    static let testing = true
    #else
    static let testing = false
    #endif
}

/// Photo grids: the phone's fixed columns; on the Mac as many as the window holds, at the size the person set
/// (the slider, ⌘+ and ⌘−), as in Photos and Lightroom.
/// The size of the photos in the grid, in the toolbar (Mac only).
struct TileSlider: View {
    @Binding var tile: Double
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.grid.3x3").imageScale(.small).foregroundStyle(.secondary)
            Slider(value: $tile, in: PFGrid.tileRange).frame(width: 110)
            Image(systemName: "square.grid.2x2").imageScale(.small).foregroundStyle(.secondary)
        }
        .accessibilityLabel("照片大小")
    }
}

enum PFGrid {
    static func columns(phone: Int, spacing: CGFloat, tile: Double) -> [GridItem] {
        #if targetEnvironment(macCatalyst)
        [GridItem(.adaptive(minimum: CGFloat(tile)), spacing: spacing)]
        #else
        Array(repeating: GridItem(.flexible(), spacing: spacing), count: phone)
        #endif
    }
    static let tileRange: ClosedRange<Double> = 90...320
}

extension View {
    /// ⌘+ and ⌘− for the size of the photos in the grid (Mac only). Off while a photo is open over the grid, where
    /// the same keys zoom the photo.
    @ViewBuilder
    func gridSizeKeys(_ tile: Binding<Double>, enabled: Bool = true) -> some View {
        #if targetEnvironment(macCatalyst)
        background {
            Group {
                Button("放大照片") { tile.wrappedValue = min(tile.wrappedValue + 30, PFGrid.tileRange.upperBound) }
                    .keyboardShortcut("=", modifiers: .command)
                Button("缩小照片") { tile.wrappedValue = max(tile.wrappedValue - 30, PFGrid.tileRange.lowerBound) }
                    .keyboardShortcut("-", modifiers: .command)
            }
            .disabled(!enabled)
            .opacity(0)
            .allowsHitTesting(false)
        }
        #else
        self
        #endif
    }

    /// Sizes that line up in columns.
    func numbers() -> some View { monospacedDigit() }
}

// MARK: - publishing states, shared by several screens

func stateText(_ result: PubPlatform) -> String {
    if result.dryRunDone { return Build.testing ? "试运行完成" : "未发布" }
    return result.takenBack ? "已撤回" : stateText(result.state)
}

func stateText(_ s: PubState) -> String {
    switch s {
    case .uploading: return "上传中"
    case .queued: return "排队中"
    case .scheduled: return "定时发布"
    case .running: return "发布中"
    case .done: return "已发布"
    case .failed: return "发布失败"
    case .ready: return "待发布"
    case .needsUser: return "需处理"
    }
}

func stateColor(_ s: PubState) -> Color {
    switch s {
    case .done: return PF.ok
    case .failed, .needsUser, .ready: return .orange
    default: return .secondary
    }
}

func timeText(_ r: PubRecord) -> String {
    let f = DateFormatter()
    f.dateFormat = "M月d日 HH:mm"
    if let s = r.scheduled, r.active { return f.string(from: s) + " 发" }
    return f.string(from: r.at)
}

/// One line describing where a collection stands: how many photos and what its posts did.
func collectionStatus(_ c: PCollection, posts: [Post]) -> String {
    let n = "\(c.ids.count) 张"
    if posts.contains(where: \.isActive) { return n + " · 发布中" }
    // Each platform once: a collection with several 发布稿 on 小红书 read 「已发布小红书、抖音、小红书、朋友圈、小红书…」.
    var sent: [String] = []
    for p in posts where p.state?.published == true && !sent.contains(p.platform.label) { sent.append(p.platform.label) }
    if !sent.isEmpty { return n + " · 已发布" + sent.joined(separator: "、") }
    // How many posts it has is on the 发布稿 row under the title.
    return n
}

/// Where one post stands, in a few words.
func postStatus(_ post: Post) -> String {
    let n = post.isVideo ? "视频" : "\(post.ids.count) 张"
    guard let r = post.shown else { return n + " · 草稿" }
    if let s = r.state(post.platform) {
        if s.state == .scheduled { return n + " · " + timeText(r) }
        return n + " · " + stateText(s)
    }
    return n
}

extension Platform {
    /// The brand color used for the small dot next to a platform's name.
    var tint: Color {
        switch self {
        case .xhs: return Color(hex: 0xFF2442)
        case .dy: return Color(hex: 0x161823)
        case .sph: return Color(hex: 0xFA9D3B)
        case .mo: return Color(hex: 0x6F8F84)
        case .bili: return Color(hex: 0xFB7299)
        case .x: return Color(hex: 0x536471)
        case .wx: return Color(hex: 0x4C78A8)
        }
    }
    var symbol: String {
        switch self {
        case .xhs: return "book.closed"
        case .dy: return "music.note"
        case .sph: return "play.rectangle"
        case .mo: return "circle.hexagongrid"
        case .bili: return "play.tv"
        case .x: return "bubble.left"
        case .wx: return "doc.richtext"
        }
    }
}

// MARK: - toast

@MainActor
final class Toaster: ObservableObject {
    struct Item: Identifiable {
        let id = UUID()
        let text: String
        let undo: (() -> Void)?
    }

    @Published var item: Item?

    func show(_ text: String, undo: (() -> Void)? = nil) {
        let next = Item(text: text, undo: undo)
        withAnimation(.spring(duration: 0.35)) { item = next }
        Task {
            try? await Task.sleep(for: .seconds(3.2))
            if item?.id == next.id { withAnimation(.easeOut(duration: 0.25)) { item = nil } }
        }
    }
}

struct ToastView: View {
    @EnvironmentObject private var toaster: Toaster

    var body: some View {
        if let it = toaster.item {
            HStack(spacing: 14) {
                Text(it.text).font(.subheadline).lineLimit(2)
                if let undo = it.undo {
                    Button("撤销") {
                        undo()
                        withAnimation { toaster.item = nil }
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .glassBackground(in: .capsule)
            .padding(.horizontal, 24)
            .padding(.bottom, 96)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(it.id)
        }
    }
}
