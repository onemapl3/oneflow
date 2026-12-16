import CoreLocation
import Foundation

/// Suggests collections for a new project: photos split where the shooting time jumps or the place moves,
/// named after the place (Apple's reverse geocoder) or the day.
enum Grouper {
    static func suggest(_ items: [PItem]) async -> [Suggestion] {
        let dated = items.compactMap { it -> (PItem, Date)? in it.date.map { (it, $0) } }.sorted { $0.1 < $1.1 }
        guard dated.count >= 6 else { return [] }
        var groups: [[PItem]] = []
        var cur: [PItem] = []
        var lastDate: Date?
        for (it, date) in dated {
            if let last = cur.last, let ld = lastDate {
                var far = false
                if let a = last.lat, let b = last.lon, let c = it.lat, let d = it.lon {
                    far = CLLocation(latitude: a, longitude: b).distance(from: CLLocation(latitude: c, longitude: d)) > 20_000
                }
                if date.timeIntervalSince(ld) > 4 * 3600 || far {
                    groups.append(cur)
                    cur = []
                }
            }
            cur.append(it)
            lastDate = date
        }
        if !cur.isEmpty { groups.append(cur) }
        let big = groups.filter { $0.count >= 3 }
        guard big.count >= 2 else { return [] }

        // Name each group, then merge neighbours that got the same place (several days in one spot).
        var named: [(String, [PItem])] = []
        for g in big.prefix(10) {
            let name = await placeName(g) ?? dayName(g.first?.date)
            if let i = named.firstIndex(where: { $0.0 == name }) {
                named[i].1.append(contentsOf: g)
            } else {
                named.append((name, g))
            }
        }
        guard named.count >= 2 else { return [] }
        return named.map { Suggestion(name: $0.0, ids: $0.1.map(\.id)) }
    }

    private static func placeName(_ g: [PItem]) async -> String? {
        let pts = g.compactMap { i -> (Double, Double)? in
            guard let a = i.lat, let b = i.lon else { return nil }
            return (a, b)
        }
        guard !pts.isEmpty else { return nil }
        let lat = pts.map(\.0).reduce(0, +) / Double(pts.count)
        let lon = pts.map(\.1).reduce(0, +) / Double(pts.count)
        let loc = CLLocation(latitude: lat, longitude: lon)
        guard let pm = try? await CLGeocoder().reverseGeocodeLocation(loc, preferredLocale: Locale(identifier: "zh_CN")).first else {
            return nil
        }
        let raw = pm.areasOfInterest?.first ?? pm.subLocality ?? pm.locality ?? pm.subAdministrativeArea ?? pm.administrativeArea
        return raw.map(shortPlace)
    }

    /// "甲地蒙古自治州" -> "甲地", "新城地区" -> "新城", "示例城市" -> "示例城".
    static func shortPlace(_ name: String) -> String {
        let suffixes = ["蒙古自治州", "哈萨克自治州", "柯尔克孜自治州", "藏族自治州", "回族自治州", "自治州", "自治县",
                        "自治区", "特别行政区", "地区", "盟", "市", "县", "区"]
        for suf in suffixes where name.hasSuffix(suf) && name.count - suf.count >= 2 {
            return String(name.dropLast(suf.count))
        }
        return name
    }

    private static func dayName(_ d: Date?) -> String {
        guard let d else { return "未命名" }
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return f.string(from: d)
    }
}
