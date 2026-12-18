import AuthenticationServices
import CryptoKit
import Foundation
import SwiftUI
import UIKit

// OneFlow 官方服务器: someone with no server of their own signs in
// with Apple and gets a space of their own on it: their devices, projects and 发布机, nobody else's. The phone signs in with
// Apple's own sheet; the Mac (from the website, no Apple sign-in in the app) in a browser window. A 发布机 opened in the space
// turns up on every phone of it with no pairing. The relay side is ops/relay/space.py (README 「用 Apple 登录开空间」).

/// Where the official relay is. An open-source build can put its own server here, or leave it empty: then 「OneFlow 官方服务器」
/// is not offered anywhere.
enum OfficialRelay {
    static let address = ""
    /// Where it is, said only on the privacy page (the small print elsewhere says no place); empty: no place is said.
    static let place = ""

    /// 「服务器在美国，」 on the privacy page, or nothing when no place is set.
    static var serverAt: String { place.isEmpty ? "" : "服务器在\(place)，" }

    static var url: URL? {
        #if PUBFLOW_TESTING
        // `-pfOfficialRelay <url>`: a relay on this Mac in its place (ops/tests/official_local.sh).
        if let test = arg("-pfOfficialRelay") { return URL(string: test) }
        #endif
        return address.isEmpty ? nil : URL(string: address)
    }

    static var offered: Bool { url != nil }

    /// `relay` is the official one (written with or without its port).
    static func isOfficial(_ relay: URL) -> Bool {
        guard let url else { return false }
        return PairedPublisher.key(relay: relay, publisher: "") == PairedPublisher.key(relay: url, publisher: "")
    }

    #if PUBFLOW_TESTING
    static func arg(_ flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count, !args[i + 1].isEmpty else { return nil }
        return args[i + 1]
    }

    /// `-pfFakeApple <url>`: a stand-in for Apple (ops/tests/fake_apple.py) signs the token Apple's sheet would give, so a
    /// simulator with no Apple account can sign in to a relay on this Mac.
    static var fakeApple: URL? { arg("-pfFakeApple").flatMap(URL.init(string:)) }
    #endif
}

/// The official relay's refusals that waiting a minute does not change: the month or the storage full, sign-ups full or
/// closed, the space full or turned off. Not retried; their own words are said at once where the state is.
enum RelayLimit {
    static let codes: Set<String> = [
        "quota_exceeded", "machine_quota_exceeded", "space_storage_full", "disk_full", "signup_full", "signup_closed",
        "signup_day_limit", "signup_source_limit", "space_members_full", "space_publishers_full", "space_disabled",
    ]

    static func final(_ body: Data) -> Bool {
        guard let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let code = o["code"] as? String else { return false }
        return codes.contains(code)
    }
}

/// Signing in with Apple: the sheet on iPhone and iPad, a browser window on the Mac.
@MainActor
enum AppleSignIn {
    struct Cancelled: Error {}

    /// The sheet or browser session under way, and its delegate: kept alive until it answers.
    private static var holding: [AnyObject] = []

    /// A random string, URL-safe (a nonce, a PKCE verifier).
    static func random() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URL
    }

    static func sha256Hex(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

    /// iPhone, iPad: Apple's sheet, asking for neither name nor email. What goes to the relay is the token and the nonce it
    /// was asked with (the token carries its SHA-256).
    static func native() async throws -> [String: String] {
        let nonce = random()
        #if PUBFLOW_TESTING
        if let fake = OfficialRelay.fakeApple {
            var r = URLRequest(url: fake.appending(path: "sign"), timeoutInterval: 15)
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: ["aud": Bundle.main.bundleIdentifier ?? "", "nonce": sha256Hex(nonce)])
            let (data, _) = try await URLSession.shared.data(for: r)
            guard let token = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["idToken"] as? String else {
                throw SpaceClient.SpaceError.badResponse
            }
            return ["idToken": token, "nonce": nonce]
        }
        #endif
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = []
        request.nonce = sha256Hex(nonce)
        let sheet = AppleSheet()
        defer { holding = [] }
        let token = try await withCheckedThrowingContinuation { (done: CheckedContinuation<String, Error>) in
            sheet.done = done
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = sheet
            controller.presentationContextProvider = sheet
            holding = [sheet, controller]
            controller.performRequests()
        }
        return ["idToken": token, "nonce": nonce]
    }

    /// The Mac: a browser window to the relay's start, which goes on to Apple and comes back as oneflow://auth?ticket=…; the
    /// ticket is worth something only with the verifier this App kept (PKCE).
    static func web(relay: URL) async throws -> [String: String] {
        let verifier = random()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var c = URLComponents(url: relay.appending(path: "space/auth/apple/start"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "challenge", value: challenge)]
        let back: URL
        #if PUBFLOW_TESTING
        back = OfficialRelay.fakeApple != nil ? try await playBrowser(c.url!) : try await browser(c.url!)
        #else
        back = try await browser(c.url!)
        #endif
        let items = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let ticket = items.first(where: { $0.name == "ticket" })?.value else {
            // Cancelled on Apple's page counts too: the person sees why nothing happened (the panel closing is `Cancelled`).
            throw unfinished
        }
        return ["ticket": ticket, "verifier": verifier]
    }

    /// The browser sign-in came back with no ticket, or was closed half way.
    private static let unfinished = SpaceClient.SpaceError.http(401, "Apple 登录没完成，请重试。")

    /// The browser sign-in under way, and who waits for its answer.
    private static var browsing: ASWebAuthenticationSession?
    private static var waiting: CheckedContinuation<URL, Error>?

    /// The panel it was started from closed: the browser's part stops too (its window, or its asking first).
    static func cancel() {
        browsing?.cancel()
        finish(.failure(Cancelled()))
    }

    private static func finish(_ result: Result<URL, Error>) {
        browsing = nil
        holding = []
        waiting?.resume(with: result)
        waiting = nil
    }

    private static func browser(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { done in
            waiting = done
            let anchor = AppleSheet()
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "oneflow") { url, error in
                Task { @MainActor in
                    if let url { return finish(.success(url)) }
                    // The browser closed before it came back: not finished, said so (`cancel()` has answered already).
                    let closed = error == nil || (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    finish(.failure(closed ? unfinished : error!))
                }
            }
            session.presentationContextProvider = anchor
            browsing = session
            holding = [anchor, session]
            if !session.start() { finish(.failure(unfinished)) }
        }
    }

    #if PUBFLOW_TESTING
    /// `-pfFakeApple` on the Mac: what the browser does, done here: the relay's start, Apple's page posting its form back, the
    /// relay's answer (oneflow://…). A test copy signs in with no browser at all: Apple's real page wants a real account. (The
    /// system's 「想要使用 … 登录」 before the browser is UserNotificationCenter's dialog, its 继续 and 取消 clickable by element.)
    private static func playBrowser(_ start: URL) async throws -> URL {
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        func location(_ request: URLRequest) async throws -> URL {
            let (_, response) = try await session.data(for: request)
            guard let to = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"), let url = URL(string: to) else {
                throw SpaceClient.SpaceError.badResponse
            }
            return url
        }
        func plain(_ s: Substring) -> String {
            s.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#x27;", with: "'")
                .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&amp;", with: "&")
        }
        let (data, _) = try await session.data(from: try await location(URLRequest(url: start)))
        let page = String(decoding: data, as: UTF8.self)
        guard let action = try page.firstMatch(of: Regex(#"action="([^"]*)""#))?[1].substring,
              let to = URL(string: plain(action)) else { throw SpaceClient.SpaceError.badResponse }
        var form = URLComponents()
        form.queryItems = try page.matches(of: Regex(#"name="([^"]*)" value="([^"]*)""#)).compactMap { m in
            guard let name = m[1].substring, let value = m[2].substring else { return nil }
            return URLQueryItem(name: plain(name), value: plain(value))
        }
        var post = URLRequest(url: to)
        post.httpMethod = "POST"
        post.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        post.httpBody = Data((form.percentEncodedQuery ?? "").utf8)
        return try await location(post)
    }
    #endif
}

#if PUBFLOW_TESTING
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif

private final class AppleSheet: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding,
    ASWebAuthenticationPresentationContextProviding {
    var done: CheckedContinuation<String, Error>?

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        let credential = authorization.credential as? ASAuthorizationAppleIDCredential
        if let data = credential?.identityToken, let token = String(data: data, encoding: .utf8) {
            done?.resume(returning: token)
        } else {
            done?.resume(throwing: SpaceClient.SpaceError.badResponse)
        }
        done = nil
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        done?.resume(throwing: (error as? ASAuthorizationError)?.code == .canceled ? AppleSignIn.Cancelled() : error)
        done = nil
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { Self.window }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { Self.window }

    private static var window: UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first ?? UIWindow()
    }
}

extension Data {
    /// Base64URL without padding (RFC 7636).
    fileprivate var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// This device's place on the official relay: signing in, the month's use, and deleting it all.
@MainActor
final class OfficialAccount: ObservableObject {
    static let shared = OfficialAccount()

    enum Phase: Equatable {
        case idle
        case signingIn
        case deleting
        case leaving
        /// What went wrong, in the relay's own words when it gave them ("官方服务器还没开放注册。").
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var usage: SpaceClient.Usage?

    /// Signed in with Apple on the relay this build calls official.
    var connected: Bool { SpaceSync.shared.officialIdentity != nil }

    /// Apple's sheet (a browser window on the Mac), then into the space of that Apple account. True when in.
    @discardableResult
    func signIn() async -> Bool {
        guard let relay = OfficialRelay.url, phase != .signingIn else { return false }
        phase = .signingIn
        do {
            #if targetEnvironment(macCatalyst)
            let apple = try await AppleSignIn.web(relay: relay)
            #else
            let apple = try await AppleSignIn.native()
            #endif
            try await SpaceSync.shared.signIn(relay: relay, apple: apple)
            phase = .idle
            if CloudSync.shared.route == nil { CloudSync.shared.choose(.official) }
            await SpaceSync.shared.refreshNow()
            return true
        } catch is AppleSignIn.Cancelled {
            phase = .idle
        } catch {
            phase = .failed(Self.say(error, doing: "登录"))
        }
        return false
    }

    func refreshUsage() async {
        guard let client = SpaceSync.shared.officialClient else { usage = nil; return }
        if let u = try? await client.usage() { usage = u }
    }

    /// Sets what `GET space/devices` said with the rest (`SpaceSync.refreshNow`).
    func took(_ quota: SpaceClient.Usage?) { if let quota { usage = quota } }

    /// 删除我在官方服务器上的数据: the space and everything in it on the relay, then this device as it was before signing in.
    func deleteAll() async {
        guard let client = SpaceSync.shared.officialClient else { return }
        phase = .deleting
        do {
            try await client.deleteSpace()
            forgetHere()
            phase = .idle
        } catch {
            phase = .failed(Self.say(error, doing: "删除"))
        }
    }

    /// 退出登录: only this device leaves the space (`DELETE space/members/<its own>`); the other devices and what is on the
    /// server stay. Then this device as it was before signing in. A key the relay no longer knows has left already.
    func signOut() async {
        guard let client = SpaceSync.shared.officialClient, let me = SpaceSync.shared.officialIdentity?.memberID else { return }
        phase = .leaving
        do {
            try await client.removeMember(me)
        } catch SpaceClient.SpaceError.http(let code, _) where code == 401 || code == 404 {
        } catch {
            phase = .failed(Self.say(error, doing: "退出登录"))
            return
        }
        forgetHere()
        phase = .idle
    }

    /// This device out of the official space: its keys, the 发布机 it had from there, this Mac's own 发布机 there.
    func forgetHere() {
        guard let relay = SpaceSync.shared.officialIdentity?.relayURL else { return }
        let book = PublisherBook.shared
        for p in book.saved.publishers where OfficialRelay.isOfficial(p.relay) { book.remove(p.id) }
        #if targetEnvironment(macCatalyst)
        if RelayIdentity.spaceOpened()?.relay == relay {
            MacWorker.shared.setOn(false)
            RelayIdentity.forgetSpaceOpened()
        }
        #endif
        SpaceSync.shared.resetMembership()
        usage = nil
    }

    func clearFailure() { if case .failed = phase { phase = .idle } }

    /// The relay's own words when it gave them; else one sentence: what happened and what to do. Never the system's own words
    /// after ours (「连不上 OneFlow 官方服务器：无法连接服务器。」 said one thing twice).
    static func say(_ error: Error, doing: String = "操作") -> String {
        let offline = "连不上 OneFlow 官方服务器，请检查网络后再试。"
        if let e = error as? SpaceClient.SpaceError {
            switch e {
            case let .http(_, msg) where msg.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }): return msg
            case .network, .timeout: return offline
            case let .http(code, _) where code >= 500: return "OneFlow 官方服务器暂时无法使用，请稍后再试。"
            default: break
            }
        }
        if error is URLError { return offline }
        if let e = error as? ASAuthorizationError, e.code == .unknown || e.code == .notHandled {
            return "请先在系统设置里登录 Apple 账户，再回来重试。"
        }
        return doing + "没有完成，请稍后再试。"
    }
}
