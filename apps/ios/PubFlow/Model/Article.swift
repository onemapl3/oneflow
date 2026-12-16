import Foundation


/// One piece of an article's body.
struct ArticleBlock: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case heading, text, photo }

    var id = UUID()
    var kind: Kind
    /// The words of a 小标题 or a paragraph; a photo's caption.
    var text = ""
    /// A photo's id in the project (`kind == .photo`).
    var photo: String?

    static func text(_ s: String = "") -> ArticleBlock { ArticleBlock(kind: .text, text: s) }
    static func heading(_ s: String = "") -> ArticleBlock { ArticleBlock(kind: .heading, text: s) }
    static func photo(_ id: String) -> ArticleBlock { ArticleBlock(kind: .photo, photo: id) }
}

struct Article: Codable, Hashable {
    var title = ""
    /// 摘要: what a feed shows under the title (公众号 takes up to 120 characters).
    var summary = ""
    /// The cover: a photo of the project. Nil: the first photo of the body, else none.
    var cover: String?
    var blocks: [ArticleBlock] = [.text()]
    /// The project's frame and watermark on its photos. Nil or false: the photos as they are.
    var framed: Bool?

    static let summaryLimit = 120

    /// The cover as it goes out: the one picked, else the first photo of the body.
    var coverPhoto: String? { cover ?? blocks.first { $0.kind == .photo }?.photo }

    /// Every photo of the article, the cover first, each once.
    var photos: [String] {
        var seen = Set<String>()
        return ([coverPhoto] + blocks.map(\.photo)).compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    /// The words of the body, 小标题 and paragraphs, without the photos.
    var words: String {
        blocks.filter { $0.kind != .photo }.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// Characters of the body, for the count under the editor.
    var count: Int { blocks.filter { $0.kind != .photo }.reduce(0) { $0 + $1.text.count } }

    var isEmpty: Bool { title.isEmpty && words.isEmpty && photos.isEmpty }

    /// The summary as it goes out: the one written, else the start of the body.
    var summaryNow: String {
        let own = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return String(own.prefix(Self.summaryLimit)) }
        return String(words.replacingOccurrences(of: "\n", with: " ").prefix(Self.summaryLimit))
    }
}
