import SwiftUI

struct PhotoFeedPreview<Pages: View>: View {
    let post: Post
    let items: [PItem]
    let room: CGSize
    let cover: CGFloat
    let page: Int
    let open: (Int) -> Void
    @ViewBuilder let pages: () -> Pages
    @EnvironmentObject private var library: PhotoLibrary
    @State private var textHeight: CGFloat = 0

    private var caption: Caption { post.caption }
    private var width: CGFloat { Dev.isMac ? room.width : min(room.width, PF.macPhone) }
    private var current: Int { min(page, items.count - 1) }

    var body: some View {
        Group {
            switch post.platform {
            case .dy: douyin
            case .bili: bilibili
            case .wx: wechat
            default: EmptyView()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
    }

    private var douyin: some View {
        let box = PostView.fit(9.0 / 16, in: room)
        let tags = caption.tags.map { "#" + $0 }.joined(separator: " ")
        let description = [caption.body, tags].filter { !$0.isEmpty }.joined(separator: " ")
        return pages()
            .frame(width: box.width, height: box.height)
            .background(.black)
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 6) {
                    if !caption.title.isEmpty {
                        Text(caption.title).font(.headline).lineLimit(1)
                    }
                    if !description.isEmpty {
                        Text(description).font(.subheadline).lineLimit(box.height < 360 ? 1 : 3)
                    }
                    if items.count > 1 {
                        HStack(spacing: 3) {
                            ForEach(items.indices, id: \.self) { index in
                                Capsule().fill(.white.opacity(index == current ? 1 : 0.35)).frame(height: 3)
                            }
                        }
                        .padding(.top, 6)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("第 \(current + 1) 张，共 \(items.count) 张")
                    }
                }
                .foregroundStyle(.white)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 24)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
                .allowsHitTesting(false)
            }
            .clipped()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("dy-stage")
    }

    private var bilibili: some View {
        let tags = caption.tags.map { "#" + $0 + "#" }.joined(separator: " ")
        let text = [caption.title, caption.body, tags].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let columns = items.count == 4 ? 2 : min(items.count, 3)
        let rows = (items.count + columns - 1) / columns
        let available = CGSize(width: width - 28, height: max(60, room.height - 28 - (text.isEmpty ? 0 : textHeight)))
        let side = min((available.width - CGFloat(columns - 1) * 4) / CGFloat(columns),
                       (available.height - CGFloat(rows - 1) * 4) / CGFloat(rows)).rounded(.down)
        let box = items.count == 1 ? PostView.fit(cover, in: available) : CGSize(width: side, height: side)
        let gridWidth = box.width * CGFloat(columns) + CGFloat(columns - 1) * 4
        return VStack(alignment: .leading, spacing: 0) {
            if !text.isEmpty {
                Text(text)
                    .font(.subheadline)
                    .lineLimit(room.height < 360 ? 2 : 7)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("bili-text")
                    .padding(.bottom, 10)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(box.width), spacing: 4), count: columns),
                      alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    RenderedPreview(item: item, style: post.shownStyle(for: item.id, library: library),
                                    frame: index + 1, width: items.count == 1 ? 1080 : 480,
                                    aspect: post.aspect, fill: items.count > 1)
                        .frame(width: box.width, height: box.height)
                        .contentShape(Rectangle())
                        .onTapGesture { open(index) }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("第 \(index + 1) 张照片")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("bili-photo-\(index)")
                }
            }
        }
        .frame(width: Dev.isMac ? gridWidth : available.width, alignment: .leading)
        .padding(14)
        .background(PF.card, in: RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous))
    }

    private var wechat: some View {
        let title = caption.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = caption.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let headline = title.isEmpty ? body.components(separatedBy: .newlines).first ?? "" : title
        let tags = caption.tags.prefix(5).map { "#" + $0 }.joined(separator: " ")
        let description = [body, tags].filter { !$0.isEmpty }.joined(separator: "\n")
        let available = CGSize(width: width, height: max(60, room.height - textHeight))
        let box = PostView.fit(max(0.75, cover), in: available)
        return VStack(spacing: 0) {
            pages()
                .frame(width: box.width, height: box.height)
                .clipped()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("wx-photos")
            VStack(alignment: .leading, spacing: 8) {
                if items.count > 1 {
                    HStack(spacing: 5) {
                        ForEach(items.indices, id: \.self) { index in
                            Circle().fill(Color.primary.opacity(index == current ? 0.85 : 0.18)).frame(width: 5, height: 5)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("第 \(current + 1) 张，共 \(items.count) 张")
                }
                Text(headline.isEmpty ? "图集" : String(headline.prefix(20)))
                    .font(.title3.weight(.semibold)).lineLimit(2)
                    .accessibilityIdentifier("wx-photo-title")
                if !description.isEmpty {
                    Text(description).lineLimit(room.height < 360 ? 1 : 3)
                        .accessibilityIdentifier("wx-photo-description")
                }
            }
            .fixedSize(horizontal: false, vertical: Dev.isMac)
            .frame(width: Dev.isMac ? box.width : width, alignment: .leading)
            .padding(.top, 10)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
        }
    }
}
