import CoreGraphics
import Foundation


/// One element as Poki lists it.
struct ScreenElement: Sendable, Equatable {
    /// Poki's number for it in the latest read: what `tap` takes.
    let number: Int
    /// The accessibility type: Button, StaticText, TextField, Image, Cell, Key, Other…
    let role: String
    /// The whole text as listed: the label, then " = " and the value when the element has both.
    let text: String
    /// In screen points, as Poki gives it. Used only to put elements in on-screen order and to tell a photo cell from
    /// a thumbnail, never to tap a point.
    let frame: CGRect
    /// "+" new since the read before, "~" moved; nil otherwise.
    let mark: Character?
    /// What Poki adds after the frame, e.g. " [collapsed]".
    let note: String

    var label: String {
        guard let r = text.range(of: " = ") else { return text }
        return String(text[..<r.lowerBound])
    }

    var value: String? {
        guard let r = text.range(of: " = ") else { return nil }
        return String(text[r.upperBound...])
    }

    var isTextInput: Bool { ["TextField", "TextView", "SearchField", "SecureTextField"].contains(role) }

    /// Top to bottom, then left to right (rows whose tops are within a few points count as one row).
    static func onScreenOrder(_ a: ScreenElement, _ b: ScreenElement) -> Bool {
        if abs(a.frame.minY - b.frame.minY) > 4 { return a.frame.minY < b.frame.minY }
        return a.frame.minX < b.frame.minX
    }
}

struct ScreenRead: Sendable {
    struct Did: Sendable, Equatable {
        enum Outcome: String, Sendable { case sent, notSent = "not_sent", unknown }
        let text: String
        let outcome: Outcome
    }

    /// How much of the screen the answer lists.
    enum Listing: Sendable, Equatable {
        /// Every element on screen (a look, or a do on a new screen).
        case all
        /// A do: only the new and moved elements; the others keep their numbers.
        case changes
        /// A do: none changed.
        case unchanged
        /// No element list at all (nothing read, nothing sent).
        case none
    }

    var raw = ""
    var isError = false
    /// The app in front as Poki names it ("rednote", "WeChat", or the bundle id).
    var app: String?
    var locked = false
    /// "read: failed": nothing could be read; the numbers of the read before stand.
    var readFailed = false
    /// `screen_changed:` of a do; nil when the answer does not say.
    var screenChanged: Bool?
    /// Numbered from 1 again: the numbers of the read before no longer apply.
    var fresh = false
    var listing: Listing = .none
    /// Poki left some elements out ("… N more not listed").
    var truncated = false
    /// Whether `elements` is the whole screen (after merging a do's changes onto the read before).
    var complete = false
    var elements: [ScreenElement] = []
    /// Numbers of the elements that went since the read before.
    var gone: [Int] = []
    var did: [Did] = []
    var errors: [String] = []
    /// `not_sent: …` lines: the do was refused as a whole (busy runner, Poki in front…).
    var refusals: [String] = []

    static let empty = ScreenRead()

    init() {}

    init(_ answer: DeviceAnswer) {
        self = ScreenRead.parse(answer.text, isError: answer.isError)
    }

    // MARK: Parsing

    static func parse(_ text: String, isError: Bool = false) -> ScreenRead {
        var r = ScreenRead()
        r.raw = text
        r.isError = isError
        for sub in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(sub)
            if let e = parseElement(line) {
                r.elements.append(e)
                continue
            }
            if line.hasPrefix("app: ") {
                let rest = line.dropFirst(5)
                let end = rest.range(of: "   read:")?.lowerBound ?? rest.endIndex
                r.app = rest[..<end].trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("screen: locked") {
                r.locked = true
            } else if line.hasPrefix("read: failed") {
                r.readFailed = true
            } else if line.hasPrefix("did: ") {
                r.did.append(parseDid(String(line.dropFirst(5))))
            } else if line.hasPrefix("error: ") {
                r.errors.append(String(line.dropFirst(7)))
            } else if line.hasPrefix("not_sent") {
                r.refusals.append(line)
            } else if line.hasPrefix("screen_changed: ") {
                r.screenChanged = line.dropFirst(16).hasPrefix("true")
            } else if line.hasPrefix("elements: none changed") {
                r.listing = .unchanged
            } else if line.hasPrefix("elements (") {
                if line.contains("only the changed are listed") {
                    r.listing = .changes
                } else {
                    r.listing = .all
                    // The first read of a session has no "+ new since" part, and numbers from 1 too.
                    r.fresh = line.contains("a new screen") || !line.contains("new since the last read")
                }
            } else if line.hasPrefix("gone since the last read: ") {
                r.gone = parseGone(String(line.dropFirst(26)))
            } else if line.hasPrefix("… ") && line.contains("more not listed") {
                r.truncated = true
            }
        }
        r.complete = r.listing == .all && !r.truncated
        return r
    }

    private static let elementPattern = try! NSRegularExpression(
        pattern: #"^([ +~])(\d+) (\S+) "(.*)" \[(-?\d+),(-?\d+),(-?\d+),(-?\d+)\](.*)$"#)

    static func parseElement(_ line: String) -> ScreenElement? {
        guard let first = line.first, first == " " || first == "+" || first == "~" else { return nil }
        let ns = line as NSString
        guard let m = elementPattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func group(_ i: Int) -> String { ns.substring(with: m.range(at: i)) }
        guard let number = Int(group(2)), let x = Double(group(5)), let y = Double(group(6)),
              let w = Double(group(7)), let h = Double(group(8)) else { return nil }
        let markText = group(1)
        return ScreenElement(number: number, role: group(3), text: group(4), frame: CGRect(x: x, y: y, width: w, height: h),
                             mark: markText == " " ? nil : markText.first, note: group(9))
    }

    /// `tap tap "Next" (sent, 108 ms)`, `{"ref":1,"type":"…"} (not_sent, 6721 ms)`, `… (unknown: cancelled)`.
    static func parseDid(_ text: String) -> Did {
        var outcome = Did.Outcome.unknown
        var best: String.Index?
        for o in [Did.Outcome.notSent, .sent, .unknown] {
            for marker in ["(\(o.rawValue),", "(\(o.rawValue):", "(\(o.rawValue))"] {
                if let r = text.range(of: marker, options: .backwards), best.map({ r.lowerBound > $0 }) ?? true {
                    best = r.lowerBound
                    outcome = o
                }
            }
        }
        return Did(text: text, outcome: outcome)
    }

    /// `11 Button "capa photo3 c", 7 Button "Done"`: only the numbers matter.
    static func parseGone(_ text: String) -> [Int] {
        var out: [Int] = []
        var atStart = true
        var digits = ""
        var inQuote = false
        for ch in text {
            if ch == "\"" { inQuote.toggle(); continue }
            if inQuote { continue }
            if atStart {
                if ch.isNumber { digits.append(ch); continue }
                if ch == " " && digits.isEmpty { continue }
                if let n = Int(digits) { out.append(n) }
                digits = ""
                atStart = false
            }
            if ch == "," { atStart = true }
        }
        if atStart, let n = Int(digits) { out.append(n) }
        return out
    }

    // MARK: Keeping the whole screen

    /// This answer laid over the read before: a do lists only what changed, so the unchanged elements (which keep
    /// their numbers) come from `before`. `complete` is false when the whole screen cannot be known from the two; the
    /// caller then reads it again with `look`.
    func merged(onto before: ScreenRead) -> ScreenRead {
        var out = self
        switch listing {
        case .all:
            return self
        case .changes:
            var kept = before.elements.filter { e in !gone.contains(e.number) && !elements.contains { $0.number == e.number } }
            kept.append(contentsOf: elements)
            out.elements = kept
            // Poki names at most 20 gone elements; with 20 there may be more.
            out.complete = before.complete && gone.count < 20 && !truncated
        case .unchanged:
            // "none changed" can still come with a "gone since the last read" line.
            out.elements = before.elements.filter { !gone.contains($0.number) }
            out.complete = before.complete && gone.count < 20
        case .none:
            // Nothing read (a busy runner, a failed read): the numbers of the read before stand.
            // After an action that may have landed, the screen is not known any more.
            out.elements = before.elements
            out.complete = before.complete && !did.contains { $0.outcome != .notSent }
        }
        if out.app == nil { out.app = before.app }
        return out
    }

    // MARK: Finding elements

    enum Match: Sendable { case exact, prefix, contains }

    /// Elements whose label matches one of `labels` (case and apostrophe style ignored), in the order of `labels`, then
    /// in on-screen order. `exact` and `prefix` look at the label; `contains` at the whole text (label and value).
    func find(_ labels: [String], _ match: Match = .exact, roles: [String]? = nil) -> [ScreenElement] {
        var out: [ScreenElement] = []
        let candidates = elements.filter { roles?.contains($0.role) ?? true }.sorted(by: ScreenElement.onScreenOrder)
        for wanted in labels.map(ScreenRead.normal) where !wanted.isEmpty {
            for e in candidates where !out.contains(where: { $0.number == e.number }) {
                let hit: Bool
                switch match {
                case .exact: hit = ScreenRead.normal(e.label) == wanted
                case .prefix: hit = ScreenRead.normal(e.label).hasPrefix(wanted)
                case .contains: hit = ScreenRead.normal(e.text).contains(wanted)
                }
                if hit { out.append(e) }
            }
        }
        return out
    }

    func first(_ labels: [String], _ match: Match = .exact, roles: [String]? = nil) -> ScreenElement? {
        find(labels, match, roles: roles).first
    }

    func has(_ labels: [String], _ match: Match = .exact, roles: [String]? = nil) -> Bool {
        first(labels, match, roles: roles) != nil
    }

    func element(_ number: Int) -> ScreenElement? { elements.first { $0.number == number } }

    /// Lower case, one kind of apostrophe and of space, trimmed.
    static func normal(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// The app in front is one of these (Poki's name for it, or its bundle id).
    func appIs(_ names: [String]) -> Bool {
        guard let app else { return false }
        let a = ScreenRead.normal(app)
        return names.contains { a == ScreenRead.normal($0) || a.contains(ScreenRead.normal($0)) }
    }

    /// The first `error:` line, or the first action not sent, in a few words for a log.
    var problem: String? {
        if let e = errors.first { return e }
        if let r = refusals.first { return r }
        if let d = did.first(where: { $0.outcome != .sent }) { return d.text }
        return nil
    }

    /// What a `type` action's did line says the field holds afterwards (`the field now reads "…"`).
    var typedReadBack: String? {
        for d in did.reversed() {
            guard let r = d.text.range(of: "the field now reads \"") else { continue }
            let rest = d.text[r.upperBound...]
            // The quote that closes it: followed by "; " or " (" or the end of the line.
            let end = [rest.range(of: "\"; "), rest.range(of: "\" (")].compactMap { $0 }.min { $0.lowerBound < $1.lowerBound }
                ?? (rest.hasSuffix("\"") ? rest.index(before: rest.endIndex)..<rest.endIndex : nil)
            if let end { return String(rest[..<end.lowerBound]) }
        }
        return nil
    }
}
