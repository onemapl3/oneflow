#if DEBUG
import AVFoundation
import Photos
import UIKit

enum LiveReport {
    @MainActor
    static func run(library: PhotoLibrary) async {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("live-report", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out = ""
        func say(_ s: String) { out += s + "\n"; try? out.write(to: dir.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8) }
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var lives: [PHAsset] = []
        PHAsset.fetchAssets(with: .image, options: o).enumerateObjects { a, _, stop in
            if a.mediaSubtypes.contains(.photoLive) { lives.append(a) }
            if lives.count >= 8 { stop.pointee = true }
        }
        say("live photos found (newest 8): \(lives.count)")
        for (n, a) in lives.enumerated() {
            say("\n== #\(n) \(a.pixelWidth)x\(a.pixelHeight) \(a.creationDate.map(String.init(describing:)) ?? "")")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("lr-\(n).mov")
            do {
                try await LivePhoto.exportVideo(a, to: url, limit: false)
                let asset = AVURLAsset(url: url)
                for t in try await asset.loadTracks(withMediaType: .video) {
                    let size = try await t.load(.naturalSize), tf = try await t.load(.preferredTransform)
                    let fds = try await t.load(.formatDescriptions)
                    let codec = fds.first.map { fourcc(CMFormatDescriptionGetMediaSubType($0)) } ?? "?"
                    let fps = try await t.load(.nominalFrameRate)
                    say("video: natural \(Int(size.width))x\(Int(size.height)) transform [\(tf.a) \(tf.b) \(tf.c) \(tf.d) \(tf.tx) \(tf.ty)] codec \(codec) fps \(fps) duration \(try await asset.load(.duration).seconds)")
                    if let fd = fds.first, let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] {
                        say("  extensions: \(ext.keys.sorted().joined(separator: ","))")
                        if let c = ext["CVCleanAperture"] { say("  cleanAperture \(c)") }
                    }
                }
                let comp = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
                say("composition renderSize \(comp.renderSize) frameDuration \(comp.frameDuration)")
                let item = PItem(id: a.localIdentifier, w: a.pixelWidth, h: a.pixelHeight, date: Date(), lat: 0, lon: 0)
                for (label, aspect) in [("original", PostAspect.original), ("3:4", PostAspect.r3x4)] {
                    let style = FrameStyle.from(look: .none, sign: false, stock: "")
                    guard let look = await LiveStyle.look(item: item, style: style, aspect: aspect, index: 0, signature: SignatureSettings(),
                                                          library: library, long: 720) else { say("no look"); continue }
                    say("[\(label)] still \(look.reference.width)x\(look.reference.height) canvas \(look.canvas.size.map(String.init(describing:)) ?? "px \(look.canvas.px)")")
                    let t0 = Date()
                    let frames = try await LiveStyle.previewFrames(video: url, look: look)
                    say("[\(label)] preview frames \(frames.images.count) drawn in \(String(format: "%.2f", Date().timeIntervalSince(t0))) s; first \(frames.images[0].size)")
                    try? frames.images[0].pngData()?.write(to: dir.appendingPathComponent("n\(n)-\(label.replacingOccurrences(of: ":", with: "x"))-frame0.png"))
                    try? look.render(look.reference).pngData()?.write(to: dir.appendingPathComponent("n\(n)-\(label.replacingOccurrences(of: ":", with: "x"))-still.png"))
                }
                let track = try await asset.loadTracks(withMediaType: .video)[0]
                let reader = try AVAssetReader(asset: asset)
                let output = try await LiveStyle.videoOutput(asset, track)
                reader.add(output)
                reader.startReading()
                if let s = output.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(s) {
                    say("first decoded frame buffer \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))")
                    if let cg = LiveStyle.cgImage(pb) { try? UIImage(cgImage: cg).pngData()?.write(to: dir.appendingPathComponent("n\(n)-raw0.png")) }
                }
                reader.cancelReading()
            } catch {
                say("error: \(error)")
            }
            try? FileManager.default.removeItem(at: url)
        }
        say("\ndone")
    }

    @MainActor
    static func sound(library: PhotoLibrary) async {
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var lives: [PHAsset] = []
        PHAsset.fetchAssets(with: .image, options: o).enumerateObjects { a, _, stop in
            if a.mediaSubtypes.contains(.photoLive) { lives.append(a) }
            if lives.count >= 8 { stop.pointee = true }
        }
        AudioMeter.log("live check: \(lives.count) Live Photos (newest 8)")
        for (n, a) in lives.enumerated() {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("lsc-\(n).mov")
            defer { try? FileManager.default.removeItem(at: url) }
            guard (try? await LivePhoto.exportVideo(a, to: url, limit: false)) != nil,
                  let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first,
                  let span = try? await track.load(.timeRange), span.duration.seconds > 0.5 else {
                AudioMeter.log("live check: #\(n) has no sound")
                continue
            }
            let fd = try? await track.load(.formatDescriptions).first
            let asbd = fd.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            AudioMeter.log(String(format: "live check: #%d %dx%d, sound %.2f s, %@ %.0f Hz %d ch; playing it as the preview does",
                                  n, a.pixelWidth, a.pixelHeight, span.duration.seconds, fd.map { fourcc(CMFormatDescriptionGetMediaSubType($0)) } ?? "?",
                                  asbd?.mSampleRate ?? 0, Int(asbd?.mChannelsPerFrame ?? 0)))
            let item = PItem(id: a.localIdentifier, w: a.pixelWidth, h: a.pixelHeight, date: Date(), lat: 0, lon: 0)
            let model = LivePlayback()
            let t0 = Date()
            var heard = false, ran = false
            model.play(item: item, style: FrameStyle.from(look: .none, sign: false, stock: ""), aspect: .original, index: 0,
                       signature: SignatureSettings(), library: library)
            while Date().timeIntervalSince(t0) < 20 {
                try? await Task.sleep(for: .milliseconds(50))
                if model.state == .playing { ran = true }
                if model.sounding { heard = true }
                if ran, model.state != .playing { break }
            }
            AudioMeter.log(String(format: "live check: done in %.1f s, frames ran %@, sound playing with them %@, ends %@",
                                  Date().timeIntervalSince(t0), ran ? "yes" : "no", heard ? "yes" : "no", "\(model.state)"))
            return
        }
        AudioMeter.log("live check: no Live Photo with a sound among them")
    }

    private static func fourcc(_ v: FourCharCode) -> String {
        String(bytes: [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)], encoding: .ascii) ?? "\(v)"
    }
}
#endif
