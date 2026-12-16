import Foundation

// 挑图: a flag (旗标) for the first pass, stars (星级) for the second, as in the desktop PubFlow. The grids and the
// post picker filter on both — 先标旗，再在旗标里按星级筛 — and a post made without picking photos takes the
// marked ones, most stars first.

extension PItem {
    /// 0 … 5.
    var stars: Int { min(max(rating ?? 0, 0), 5) }
    var isFlagged: Bool { flag ?? false }
    /// Flagged or given stars: marked by hand.
    var isMarked: Bool { isFlagged || stars > 0 }
}

/// How a photo grid narrows and orders its photos. The filters stack: only flagged ones, at least so many stars.
struct Culling: Equatable {
    var flagged = false
    /// At least this many stars; 0: any.
    var minStars = 0
    /// Most stars first (flagged first among equal stars); otherwise the photos' own order.
    var byStars = false

    /// Some photos may be left out.
    var narrows: Bool { flagged || minStars > 0 }

    func keeps(_ it: PItem) -> Bool { (!flagged || it.isFlagged) && it.stars >= minStars }

    func apply(_ items: [PItem]) -> [PItem] {
        let kept = narrows ? items.filter(keeps) : items
        return byStars ? kept.rankedByStars : kept
    }
}

extension Array where Element == PItem {
    /// Most stars first, flagged before unflagged at the same stars, otherwise in their own order.
    var rankedByStars: [PItem] {
        enumerated()
            .sorted { a, b in
                (a.element.stars, a.element.isFlagged ? 1 : 0, -a.offset) > (b.element.stars, b.element.isFlagged ? 1 : 0, -b.offset)
            }
            .map(\.element)
    }

    var anyMarked: Bool { contains(where: \.isMarked) }
}

extension Project {
    /// The photos of `pool` (ids, in their order), skipping ids the project no longer has.
    func photos(_ pool: [String]) -> [PItem] {
        pool.compactMap { item($0) }
    }

    /// What a post takes from `pool` when no photos were picked for it: the marked ones (flagged or with stars), most
    /// stars first — 五星、四星、三星… — then flagged ones without stars, at most `limit`. Nil when nothing in the
    /// pool is marked, so the caller keeps its own choice.
    func picksByStars(_ pool: [String], limit: Int) -> [String]? {
        let marked = photos(pool).filter(\.isMarked)
        guard !marked.isEmpty else { return nil }
        return Array(marked.rankedByStars.prefix(limit).map(\.id))
    }
}
