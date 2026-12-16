import Foundation

struct VideoTimeline: Equatable {
    struct Clip: Equatable {
        var id: String
        var photo: String
        var t0: Double
        var t1: Double
        var length: Double { t1 - t0 }
    }

    var clips: [Clip]
    var total: Double
    /// Where the video starts in the song, seconds into the file.
    var songStart: Double
    /// Photos that did not fit (past 60 s, or past the end of the song).
    var dropped: Int
    /// Cut by beats: beats per photo, else nil.
    var beatsPerPhoto: Int?
    /// The cuts sit on beats (卡点 on, or cut by beats).
    var onBeat: Bool

    static let minClip = 0.25
    static let empty = VideoTimeline(clips: [], total: 0, songStart: 0, dropped: 0, beatsPerPhoto: nil, onBeat: false)

    /// `ids`: the draft's photos in order for legacy edits. `beat`: the song's analysis, nil while there is none (no song, or not yet).
    static func make(ids: [String], edit: VideoEdit, beat: BeatInfo?, maxTotal: Double = VideoEdit.maxTotal) -> VideoTimeline {
        let slides = edit.slides(from: ids)
        guard !slides.isEmpty else { return .empty }
        let hasBeat = edit.song != nil && (beat?.hasBeat ?? false)
        let nominal = min(maxTotal, slides.reduce(0) { $0 + ($1.seconds ?? edit.perPhoto) })
        if hasBeat, let b = beat, let n = edit.beatsPerPhoto {
            return byBeats(slides, edit: edit, beat: b, beatsPerPhoto: n, maxTotal: maxTotal)
        }
        // By seconds. The song bounds the video: what would run past its end is left out.
        let start = clampStart(edit.songStart ?? beat?.autoStart(length: nominal) ?? 0, beat: edit.song == nil ? nil : beat, length: nominal)
        let room = min(maxTotal, edit.song != nil && beat != nil ? (beat!.duration - start) : maxTotal)
        var cuts: [Double] = [0]
        for slide in slides {
            let t = cuts.last! + (slide.seconds ?? edit.perPhoto)
            if t > room + 0.05 { break }
            // Sums like 40 × 1.5 land a hair past 60 s: on the edge, so the file is never a frame longer.
            cuts.append(min(t, room))
        }
        if cuts.count == 1 { cuts.append(min(slides[0].seconds ?? edit.perPhoto, max(room, minClip))) }
        let snapped = false
        while cuts.count > 2, cuts[cuts.count - 1] - cuts[cuts.count - 2] < minClip { cuts.removeLast() }
        let n = cuts.count - 1
        let clips = (0..<n).map { Clip(id: slides[$0].id, photo: slides[$0].photo, t0: cuts[$0], t1: cuts[$0 + 1]) }
        return VideoTimeline(clips: clips, total: cuts[n], songStart: start, dropped: slides.count - n, beatsPerPhoto: nil, onBeat: snapped)
    }

    /// Each photo `n` beats (0: 2 or 4, whichever is nearer 2.2 s), starting on a beat; past the beats found, at the tempo.
    private static func byBeats(_ slides: [VideoSlide], edit: VideoEdit, beat b: BeatInfo, beatsPerPhoto n: Int, maxTotal: Double) -> VideoTimeline {
        let spb = 60 / b.bpm
        let bpp = n > 0 ? n : [2, 4].min { abs(Double($0) * spb - 2.2) < abs(Double($1) * spb - 2.2) }!
        let per = Double(bpp) * spb
        let nominal = min(maxTotal, Double(slides.count) * per)
        var start = edit.songStart ?? b.autoStart(length: nominal)
        if let on = b.beats.min(by: { abs($0 - start) < abs($1 - start) }), abs(on - start) < spb / 2 { start = on }
        start = clampStart(start, beat: b, length: nominal)
        let room = min(maxTotal, b.duration - start)
        var rel = b.beats.filter { $0 >= start - 0.02 }.map { max(0, $0 - start) }
        if rel.isEmpty || rel[0] > 0.08 { rel.insert(0, at: 0) }
        rel[0] = 0
        func at(_ k: Int) -> Double { k < rel.count ? rel[k] : rel[rel.count - 1] + Double(k - rel.count + 1) * spb }
        var clips: [Clip] = []
        for (i, slide) in slides.enumerated() {
            let t0 = at(i * bpp), t1 = at((i + 1) * bpp)
            if t1 > room + 0.05 { break }
            clips.append(Clip(id: slide.id, photo: slide.photo, t0: t0, t1: min(max(t1, t0 + minClip), max(room, t0 + minClip))))
        }
        while clips.count > 1, clips[clips.count - 1].length < minClip { clips.removeLast() }
        if clips.isEmpty { clips = [Clip(id: slides[0].id, photo: slides[0].photo, t0: 0, t1: max(minClip, min(per, room)))] }
        return VideoTimeline(clips: clips, total: clips.last!.t1, songStart: start, dropped: slides.count - clips.count,
                             beatsPerPhoto: bpp, onBeat: true)
    }

    private static func clampStart(_ s: Double, beat: BeatInfo?, length: Double) -> Double {
        guard let b = beat else { return max(0, s) }
        return min(max(0, s), max(0, b.duration - min(length, b.duration)))
    }

    static func nearest(_ xs: [Double], _ v: Double) -> Double {
        var lo = 0, hi = xs.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if xs[mid] < v { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0, abs(xs[lo - 1] - v) <= abs(xs[lo] - v) { return xs[lo - 1] }
        return xs[lo]
    }

    /// The clip on screen at `t`.
    func clip(at t: Double) -> Int {
        guard !clips.isEmpty else { return 0 }
        var lo = 0, hi = clips.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if clips[mid].t0 <= t { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// Shortest and longest photo, for 「卡点后 1.4–1.6 秒」.
    var lengths: ClosedRange<Double>? {
        guard let lo = clips.map(\.length).min(), let hi = clips.map(\.length).max() else { return nil }
        return lo...hi
    }
}
