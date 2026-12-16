#if DEBUG
import QuartzCore
import UIKit

/// Debug builds, on a device where nothing can be filmed: `-pfHitch` writes how smoothly the screen moves (frames per second,
/// the longest wait for a frame, how many frames came late) once a second to Documents/hitch.txt, `-pfSelfShot` saves the
/// screen twice a second to Documents/selfshots/ (the app's own window, no glass), and `DebugProbe.note` puts a line in the
/// hitch file (what the app was doing). Read from the Mac with devicectl.
@MainActor
enum DebugProbe {
    private static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private static var meter: Meter?
    private static var timer: Timer?
    private static var started = false
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func start(_ args: [String]) {
        guard !started else { return }
        started = true
        if args.contains("-pfHitch") {
            try? FileManager.default.removeItem(at: docs.appendingPathComponent("hitch.txt"))
            meter = Meter()
        }
        if args.contains("-pfSelfShot") {
            let dir = docs.appendingPathComponent("selfshots", isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else { return }
                    let img = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: false) }
                    try? img.jpegData(compressionQuality: 0.8)?.write(to: dir.appendingPathComponent(stamp.string(from: Date()).replacingOccurrences(of: ":", with: "-") + ".jpg"))
                }
            }
        }
    }

    static func note(_ text: String) {
        guard meter != nil else { return }
        append("\(stamp.string(from: Date())) -- \(text)")
    }

    fileprivate static func append(_ line: String) {
        let url = docs.appendingPathComponent("hitch.txt")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data((line + "\n").utf8))
            try? h.close()
        } else {
            try? (line + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    @MainActor private final class Meter: NSObject {
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private var windowStart: CFTimeInterval = 0
        private var frames = 0, late = 0
        private var longest: CFTimeInterval = 0

        override init() {
            super.init()
            link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link?.add(to: .main, forMode: .common)
        }

        @objc private func tick(_ l: CADisplayLink) {
            let now = l.timestamp
            if last > 0 {
                let gap = now - last
                longest = max(longest, gap)
                if gap > l.duration * 1.6 { late += 1 }
            }
            last = now
            frames += 1
            if windowStart == 0 { windowStart = now }
            if now - windowStart >= 1 {
                // Only seconds in which something moved are worth a line (a still screen draws no frames).
                DebugProbe.append("\(DebugProbe.stamp.string(from: Date())) fps \(String(format: "%.0f", Double(frames) / (now - windowStart))) longest \(Int(longest * 1000)) ms late \(late)/\(frames)")
                windowStart = now; frames = 0; late = 0; longest = 0
            }
        }
    }
}
#endif
