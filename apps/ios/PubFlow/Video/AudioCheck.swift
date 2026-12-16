#if DEBUG
import AVFoundation
import AudioToolbox
import CoreAudio
import MediaToolbox
import SwiftUI

enum AudioMeter {
    static let on = ProcessInfo.processInfo.arguments.contains("-pfAudioMeter") || check
    static let check = ProcessInfo.processInfo.arguments.contains("-pfAudioCheck")
    static let old = ProcessInfo.processInfo.arguments.contains("-pfAudioOld")

    private static let lock = NSLock()
    nonisolated(unsafe) private static var peak: Float = 0
    nonisolated(unsafe) private static var frames = 0
    nonisolated(unsafe) private static var last = Date()
    /// The last second's peak, for the check screen.
    nonisolated(unsafe) static var lastPeak: Float = 0

    static func log(_ s: String) {
        guard on else { return }
        NSLog("PF-AUDIO %@", s)
        DebugLog.write("PF-AUDIO " + s)
    }

    /// A tap on the preview's song: sees every sample the player puts out, after the volume and fades.
    static func tap() -> MTAudioProcessingTap? {
        guard on else { return nil }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: nil,
            init: nil, finalize: nil, prepare: nil, unprepare: nil,
            process: { tap, n, _, buffers, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, n, buffers, flagsOut, nil, framesOut) == noErr else { return }
                var p: Float = 0
                for b in UnsafeMutableAudioBufferListPointer(buffers) {
                    guard let d = b.mData else { continue }
                    let f = d.assumingMemoryBound(to: Float.self)
                    for i in 0..<(Int(b.mDataByteSize) / MemoryLayout<Float>.size) { p = max(p, abs(f[i])) }
                }
                AudioMeter.add(p, frames: Int(framesOut.pointee))
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr else {
            log("tap could not be made")
            return nil
        }
        return tap
    }

    static func add(_ p: Float, frames n: Int) {
        lock.lock()
        defer { lock.unlock() }
        peak = max(peak, p)
        frames += n
        let now = Date()
        guard now.timeIntervalSince(last) >= 1 else { return }
        lastPeak = peak
        NSLog("PF-AUDIO level peak %.1f dBFS over %d frames", peak > 0 ? 20 * log10(peak) : -160, frames)
        DebugLog.write(String(format: "PF-AUDIO level peak %.1f dBFS over %d frames", peak > 0 ? 20 * log10(peak) : -160, frames))
        peak = 0
        frames = 0
        last = now
    }

    /// The session, the route and the player when playing starts.
    @MainActor static func playing(_ player: AVPlayer) {
        guard on else { return }
        let s = AVAudioSession.sharedInstance()
        let outs = s.currentRoute.outputs.map { "\($0.portType.rawValue)" }.joined(separator: ",")
        let item = player.currentItem
        let sound = item?.asset.tracks(withMediaType: .audio) ?? []
        let span = sound.first?.timeRange.duration.seconds ?? 0
        log(String(format: "play: category=%@ route=%@ outputVolume=%.2f player.volume=%.2f muted=%d soundTracks=%d soundSeconds=%.2f mix=%d",
                   s.category.rawValue, outs, s.outputVolume, player.volume, player.isMuted ? 1 : 0, sound.count, span,
                   item?.audioMix == nil ? 0 : 1))
    }
}

/// Debug lines kept in the app's temporary folder (`tmp/pf-meter.log`), to be copied off a device that is not watched
/// (`devicectl device copy from --domain-type appDataContainer`).
enum DebugLog {
    private static let lock = NSLock()
    static let url = FileManager.default.temporaryDirectory.appendingPathComponent("pf-meter.log")

    static func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        let stamp = String(format: "%.3f ", Date().timeIntervalSince1970)
        guard let data = (stamp + line + "\n").data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}

@MainActor
final class FrameMeter: NSObject {
    static let shared = FrameMeter()
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var since: CFTimeInterval = 0
    private var frames = 0
    private var hitches = 0
    private var worst: CFTimeInterval = 0
    private var expected: CFTimeInterval = 1.0 / 60

    static func start() {
        guard ProcessInfo.processInfo.arguments.contains("-pfFrameMeter"), shared.link == nil else { return }
        let l = CADisplayLink(target: shared, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        shared.link = l
        DebugLog.write("PF-FRAMES start, screen up to \(UIScreen.main.maximumFramesPerSecond) fps")
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = l.timestamp
        if last > 0 {
            let dt = now - last
            expected = max(1.0 / 120, l.targetTimestamp - l.timestamp)
            frames += 1
            worst = max(worst, dt)
            if dt > expected * 1.5 { hitches += 1 }
        } else {
            since = now
        }
        last = now
        if now - since >= 1 {
            DebugLog.write(String(format: "PF-FRAMES %d fps, longest %.1f ms, hitches %d", frames, worst * 1000, hitches))
            frames = 0
            hitches = 0
            worst = 0
            since = now
        }
    }
}

/// `-pfAudioCheck`: the preview's sound path, metered, on any phone or iPad, no photos needed.
struct AudioCheckView: View {
    @State private var player = AVPlayer()
    @State private var status = "准备中"
    @State private var level: Float = 0

    var body: some View {
        VStack(spacing: 16) {
            Text("音乐视频声音自检").font(.headline)
            Text(status).font(.footnote).multilineTextAlignment(.center)
            Text(String(format: "电平 %.1f dBFS", level > 0 ? 20 * log10(level) : -160)).font(.title2.monospacedDigit())
                .accessibilityIdentifier("audio-level")
            Button("重新播放") { Task { await start() } }.buttonStyle(.borderedProminent)
        }
        .padding(24)
        .task { await start() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                level = AudioMeter.lastPeak
            }
        }
    }

    private func start() async {
        guard let song = DemoSong.make() else { status = "演示歌曲没能生成"; return }
        var e = VideoEdit(song: song.lastPathComponent)
        e.songStart = 20
        e.perPhoto = 2
        let tl = VideoTimeline.make(ids: ["a", "b", "c", "d", "e"], edit: e, beat: nil)
        let size = VideoAspect.r16x9.size(short: 360)
        let frames = VideoFrames(size: size, keep: 9) { id, size in
            let i = CGFloat(Int(id.unicodeScalars.first?.value ?? 0) % 5)
            let img = UIGraphicsImageRenderer(size: size).image { ctx in
                UIColor(hue: i / 5, saturation: 0.5, brightness: 0.8, alpha: 1).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }
            return img.cgImage
        }
        await frames.ensure(tl.clips.map(\.id))
        let r = VideoRenderer(timeline: tl, look: .clean, frames: frames)
        do {
            let item = try await VideoComposition.playerItem(renderer: r, song: song, songStart: tl.songStart, volume: 1, fadeOut: false)
            player.replaceCurrentItem(with: item)
            player.actionAtItemEnd = .none
            VideoSession.soundOn()
            await player.seek(to: .zero)
            player.play()
            AudioMeter.playing(player)
            status = (AudioMeter.old ? "旧写法（0.2.9）" : "新写法") + " · 播放中 · \(VideoClock.text(tl.total))"
        } catch {
            status = "播放器没能做出来：\(error.localizedDescription)"
        }
    }
}
import ReplayKit

final class AppRecorder {
    static let shared = AppRecorder()
    private var writer: AVAssetWriter?
    private var video: AVAssetWriterInput?
    private var audio: AVAssetWriterInput?
    private var started = false
    private var audioBuffers = 0
    private let q = DispatchQueue(label: "pf.record")
    static let url = FileManager.default.temporaryDirectory.appendingPathComponent("pf-app-record.mp4")

    static func start() {
        guard ProcessInfo.processInfo.arguments.contains("-pfRecordApp") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { shared.begin() }
    }

    private func begin() {
        try? FileManager.default.removeItem(at: Self.url)
        let r = RPScreenRecorder.shared()
        r.isMicrophoneEnabled = false
        r.startCapture(handler: { [weak self] buf, type, err in
            guard let self, err == nil, CMSampleBufferDataIsReady(buf) else { return }
            self.q.sync { self.take(buf, type) }
        }, completionHandler: { err in
            DebugLog.write("PF-RECORD start \(err.map { $0.localizedDescription } ?? "ok")")
            guard err == nil else { return }
            // `-pfRecordSeconds <n>`: longer than the default 25 s, to film a whole run.
            let args = ProcessInfo.processInfo.arguments
            let n = args.firstIndex(of: "-pfRecordSeconds").flatMap { args.indices.contains($0 + 1) ? Double(args[$0 + 1]) : nil } ?? 25
            DispatchQueue.main.asyncAfter(deadline: .now() + n) { self.end() }
        })
    }

    private func take(_ buf: CMSampleBuffer, _ type: RPSampleBufferType) {
        let t = CMSampleBufferGetPresentationTimeStamp(buf)
        switch type {
        case .video:
            if writer == nil {
                guard let px = CMSampleBufferGetImageBuffer(buf),
                      let w = try? AVAssetWriter(outputURL: Self.url, fileType: .mp4) else { return }
                let width = CVPixelBufferGetWidth(px), height = CVPixelBufferGetHeight(px)
                let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width / 2 * 2, AVVideoHeightKey: height / 2 * 2])
                v.expectsMediaDataInRealTime = true
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128000])
                a.expectsMediaDataInRealTime = true
                if w.canAdd(v) { w.add(v) }
                if w.canAdd(a) { w.add(a) }
                writer = w; video = v; audio = a
                w.startWriting()
                w.startSession(atSourceTime: t)
                started = true
                DebugLog.write("PF-RECORD writing \(width)x\(height)")
            }
            if started, let v = video, v.isReadyForMoreMediaData { v.append(buf) }
        case .audioApp:
            if started, let a = audio, a.isReadyForMoreMediaData {
                if a.append(buf) { audioBuffers += 1 }
            }
        default: break
        }
    }

    private func end() {
        RPScreenRecorder.shared().stopCapture { _ in
            self.q.async {
                guard let w = self.writer else { DebugLog.write("PF-RECORD nothing written"); return }
                self.started = false
                self.video?.markAsFinished(); self.audio?.markAsFinished()
                let n = self.audioBuffers
                w.finishWriting { DebugLog.write("PF-RECORD done \(w.status.rawValue) audio buffers \(n) \(w.error?.localizedDescription ?? "")") }
            }
        }
    }
}
enum HangMeter {
    nonisolated(unsafe) static var marks: [String] = []
    nonisolated(unsafe) static var began: CFAbsoluteTime = 0
    static let on = ProcessInfo.processInfo.arguments.contains("-pfFrameMeter")

    static func start() {
        guard on else { return }
        let first = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, Int.min) { _, _ in
            began = CFAbsoluteTimeGetCurrent()
            marks.removeAll(keepingCapacity: true)
        }
        let last = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, Int.max) { _, _ in
            guard began > 0 else { return }
            let ms = (CFAbsoluteTimeGetCurrent() - began) * 1000
            if ms > 40 { DebugLog.write(String(format: "PF-HANG %.0f ms: %@", ms, marks.joined(separator: ", "))) }
            began = 0
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), first, .commonModes)
        CFRunLoopAddObserver(CFRunLoopGetMain(), last, .commonModes)
    }

    static func mark(_ s: String) {
        guard on, began > 0, Thread.isMainThread else { return }
        marks.append(String(format: "%@ +%.0f", s, (CFAbsoluteTimeGetCurrent() - began) * 1000))
    }
}
#endif

/// A step marked for `HangMeter` (nothing in release builds).
@inline(__always) func hangMark(_ s: @autoclosure () -> String) {
    #if DEBUG
    HangMeter.mark(s())
    #endif
}
