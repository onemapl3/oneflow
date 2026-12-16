import XCTest
@testable import PubFlow

/// 旗标 and 星级: saves without them still load, the filters stack, and a post made without picking photos takes
/// the marked ones, most stars first.
final class CullingTests: XCTestCase {
    private func item(_ id: String, stars: Int? = nil, flag: Bool? = nil) -> PItem {
        var it = PItem(id: id, w: 4000, h: 3000)
        it.rating = stars
        it.flag = flag
        return it
    }

    func testOlderSavesLoadWithoutMarks() throws {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item("a", stars: 4, flag: true))) as! [String: Any]
        XCTAssertEqual(json["rating"] as? Int, 4)
        XCTAssertEqual(json["flag"] as? Bool, true)
        json.removeValue(forKey: "rating")
        json.removeValue(forKey: "flag")
        let back = try JSONDecoder().decode(PItem.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(back.stars, 0)
        XCTAssertFalse(back.isFlagged)
        XCTAssertFalse(back.isMarked)
        // Out-of-range stars read as 0 … 5.
        XCTAssertEqual(item("b", stars: 9).stars, 5)
        XCTAssertEqual(item("c", stars: -2).stars, 0)
    }

    func testFiltersStackAndHighStarsComeFirst() {
        let items = [item("a"), item("b", stars: 3), item("c", stars: 5, flag: true), item("d", flag: true),
                     item("e", stars: 5), item("f", stars: 3, flag: true)]
        XCTAssertEqual(Culling().apply(items).map(\.id), ["a", "b", "c", "d", "e", "f"])
        XCTAssertEqual(Culling(flagged: true).apply(items).map(\.id), ["c", "d", "f"])
        // 先标旗，再在旗标里按星级筛.
        XCTAssertEqual(Culling(flagged: true, minStars: 3).apply(items).map(\.id), ["c", "f"])
        XCTAssertEqual(Culling(minStars: 5).apply(items).map(\.id), ["c", "e"])
        // Most stars first, flagged first among equal stars, otherwise in their own order.
        XCTAssertEqual(Culling(byStars: true).apply(items).map(\.id), ["c", "e", "f", "b", "d", "a"])
        XCTAssertFalse(Culling(byStars: true).narrows)
        XCTAssertTrue(Culling(minStars: 1).narrows)
    }

    func testPostTakesTheMarkedPhotosMostStarsFirst() {
        var p = Project(name: "郊游")
        p.items = [item("a"), item("b", stars: 3), item("c", flag: true), item("d", stars: 5), item("e", stars: 4, flag: true)]
        XCTAssertEqual(p.picksByStars(["a", "b", "c", "d", "e"], limit: 18), ["d", "e", "b", "c"])
        XCTAssertEqual(p.picksByStars(["a", "b", "c", "d", "e"], limit: 2), ["d", "e"])
        // Only what is in the pool (a collection), skipping ids the project no longer has.
        XCTAssertEqual(p.picksByStars(["c", "b", "gone"], limit: 9), ["b", "c"])
        // Nothing marked: nil, and the caller keeps its own choice.
        XCTAssertNil(p.picksByStars(["a"], limit: 9))
    }

}
