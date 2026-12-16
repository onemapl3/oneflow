import Foundation

struct Platform: Sendable {
    let key: String
    let name: String
    /// A cookie belongs to the platform when its host is one of these or a subdomain of one.
    let domains: [String]
    /// Any of these (unexpired) means a logged-in session rather than a visitor's cookies.
    let loginCookies: [String]
    /// Cookies skipped on copy (e.g. X's multi-account switcher token and browser-bound Cloudflare challenge cookies).
    let excludedCookies: Set<String>
    /// The page to open after the copy: the publish page, where the login check and the publisher both start.
    let publishURL: String
    let homeURL: String

    init(key: String, name: String, domains: [String], loginCookies: [String],
         excludedCookies: Set<String> = [], publishURL: String, homeURL: String) {
        self.key = key
        self.name = name
        self.domains = domains
        self.loginCookies = loginCookies
        self.excludedCookies = excludedCookies
        self.publishURL = publishURL
        self.homeURL = homeURL
    }

    func owns(host raw: String) -> Bool {
        let host = raw.hasPrefix(".") ? String(raw.dropFirst()).lowercased() : raw.lowercased()
        return self.domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

enum Platforms {
    static let all: [Platform] = [
        Platform(
            key: "xhs", name: "小红书", domains: ["xiaohongshu.com"],
            loginCookies: ["id_token", "access-token-creator.xiaohongshu.com", "galaxy_creator_session_id", "customer-sso-sid"],
            publishURL: "https://creator.xiaohongshu.com/publish/publish?source=official&from=tab_switch&target=image",
            homeURL: "https://creator.xiaohongshu.com/new/home"),
        Platform(
            key: "dy", name: "抖音", domains: ["douyin.com"],
            loginCookies: ["sessionid", "sessionid_ss", "sid_guard"],
            publishURL: "https://creator.douyin.com/creator-micro/content/upload?default-tab=3",
            homeURL: "https://creator.douyin.com/creator-micro/home"),
        Platform(
            key: "sph", name: "视频号", domains: ["channels.weixin.qq.com"],
            loginCookies: ["sessionid"],
            publishURL: "https://channels.weixin.qq.com/platform/post/create",
            homeURL: "https://channels.weixin.qq.com/platform"),
        Platform(
            key: "bili", name: "哔哩哔哩", domains: ["bilibili.com"],
            loginCookies: ["SESSDATA"],
            publishURL: "https://member.bilibili.com/platform/upload/video/frame",
            homeURL: "https://api.bilibili.com/x/web-interface/nav"),
        Platform(
            key: "x", name: "X", domains: ["x.com", "twitter.com"],
            loginCookies: ["auth_token"],
            excludedCookies: ["auth_multi", "__cf_bm", "cf_clearance"],
            publishURL: "https://x.com/compose/post",
            homeURL: "https://x.com/home"),
        Platform(
            key: "wx", name: "公众号", domains: ["mp.weixin.qq.com"],
            loginCookies: ["slave_sid"],
            publishURL: "https://mp.weixin.qq.com/",
            homeURL: "https://mp.weixin.qq.com/"),
    ]

    static func named(_ key: String) -> Platform? { self.all.first { $0.key == key } }

    static func list(_ csv: String?) throws -> [Platform] {
        guard let csv, !csv.isEmpty else { return self.all }
        return try csv.split(separator: ",").map { part in
            guard let p = self.named(part.trimmingCharacters(in: .whitespaces)) else {
                throw Failure("unknown platform \(part); known: \(self.all.map(\.key).joined(separator: ","))")
            }
            return p
        }
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    let code: String
    init(_ description: String, code: String = "failed") {
        self.description = description
        self.code = code
    }
}
