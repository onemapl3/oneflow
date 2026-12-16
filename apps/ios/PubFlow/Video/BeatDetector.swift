import Accelerate
import AVFoundation

/// What the composer needs to know about a song.
struct BeatInfo: Equatable {
    /// Length of the song in seconds.
    var duration: Double
    /// Tempo, one decimal; 0 when none was found.
    var bpm: Double
    /// Beat times in seconds from the start of the file.
    var beats: [Double]
    /// Loudness envelope, `peaks.count` equal slices of the song, normalized to 0...1.
    var peaks: [Double]

    var hasBeat: Bool { bpm > 0 && beats.count > 2 }

    /// Start of the loudest `length`-second window, snapped to the nearest beat.
    func loudestStart(length: Double) -> Double {
        guard length > 0, duration > length + 1, !peaks.isEmpty else { return 0 }
        let perSec = Double(peaks.count) / duration
        let w = max(1, Int((length * perSec).rounded()))
        var sum = 0.0, best = -1.0, bestI = 0
        for i in peaks.indices {
            sum += peaks[i]
            if i >= w { sum -= peaks[i - w] }
            if i >= w - 1 && sum > best { best = sum; bestI = i - w + 1 }
        }
        var start = Double(bestI) / perSec
        if let near = beats.min(by: { abs($0 - start) < abs($1 - start) }) { start = near }
        return min(max(0, start), max(0, duration - length))
    }

    /// Where a music video starts when none was picked (一键出片): the loudest part, the same as the first 高潮 offered.
    func autoStart(length: Double) -> Double {
        highlights(length: length, count: 1).first ?? loudestStart(length: length)
    }

    /// Disjoint excerpts, loudest first. Return as many as fit, up to count.
    func highlights(length: Double, count: Int = 3) -> [Double] {
        guard count > 0, length > 0 else { return [] }
        guard duration > length else { return [0] }
        let limit = duration - length
        let scale = Double(peaks.count) / duration
        // Search the actual playable starts, so snapping cannot introduce an overlap
        // or move an excerpt away from the loudness for which it was selected.
        let starts: [Double]
        if beats.isEmpty {
            let packed = stride(from: 0.0, through: limit, by: length).prefix(count)
            guard !peaks.isEmpty else { return Array(packed) }
            // Loudness changes slope when either edge crosses a peak bin.
            var candidates = Set(packed)
            for i in 0...peaks.count {
                let edge = Double(i) / scale
                candidates.insert(min(limit, edge))
                candidates.insert(max(0, min(limit, edge - length)))
            }
            starts = candidates.sorted()
        } else {
            let inside = beats.prefix { $0 < limit }
            var candidates = inside.map { max(0, $0) }
            if let next = beats.dropFirst(inside.count).first,
               next - limit < limit - (inside.last ?? -.infinity) {
                candidates.append(limit)
            }
            starts = candidates
        }

        var prefix = [0.0]
        for peak in peaks { prefix.append(prefix.last! + peak) }
        func energy(to time: Double) -> Double {
            let bin = min(Double(peaks.count), time * scale)
            let i = Int(bin)
            return prefix[i] + (i < peaks.count ? (bin - Double(i)) * peaks[i] : 0)
        }
        let energies = starts.map { energy(to: $0 + length) - energy(to: $0) }

        let ranked = starts.indices.sorted {
            energies[$0] == energies[$1] ? starts[$0] < starts[$1] : energies[$0] > energies[$1]
        }
        // For equal-length excerpts, taking the earliest start at each step gives
        // the maximum number that fit. Preserve this capacity when picking by loudness.
        func capacity(_ times: [Double]) -> Int {
            var end = -Double.infinity, total = 0
            for t in times where t >= end {
                total += 1
                end = t + length
            }
            return total
        }
        func disjoint(_ a: Double, _ b: Double) -> Bool {
            min(a, b) + length <= max(a, b)
        }
        let target = min(count, capacity(starts))
        var available = starts
        var picked: [Double] = []
        for i in ranked {
            let start = starts[i]
            guard picked.allSatisfy({ disjoint($0, start) }) else { continue }
            if picked.count + 1 == target {
                picked.append(start)
                break
            }
            let remaining = available.filter { disjoint($0, start) }
            guard picked.count + 1 + capacity(remaining) >= target else { continue }
            picked.append(start)
            available = remaining
        }
        return picked
    }
}

enum BeatError: LocalizedError {
    case noAudio
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .noAudio: return "这个文件里没有声音"
        case let .unreadable(why): return "音乐读不出来：\(why)"
        }
    }
}

/// Spectral-flux onset detection and dynamic-programming beat tracking.
enum BeatDetector {
    static let sampleRate = 22050.0
    static let hop = 512
    static let win = 2048

    static func analyze(url: URL) async throws -> BeatInfo {
        let samples = try await loadMono(url: url, sampleRate: sampleRate)
        return analyze(samples: samples, sampleRate: sampleRate)
    }

    /// Decodes any audio file AVFoundation can read to mono Float32 at `sampleRate`.
    static func loadMono(url: URL, sampleRate: Double) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw BeatError.noAudio }
        let durSec = (try? await asset.load(.duration).seconds) ?? 0
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw BeatError.unreadable(error.localizedDescription) }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw BeatError.unreadable(reader.error?.localizedDescription ?? "?") }
        var samples: [Float] = []
        if durSec.isFinite && durSec > 0 && durSec < 3600 {
            samples.reserveCapacity(Int((durSec + 0.5) * sampleRate))
        }
        while let sb = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            let len = CMBlockBufferGetDataLength(block)
            let n = len / MemoryLayout<Float>.size
            guard n > 0 else { continue }
            var lengthAtOffset = 0
            var totalLength = 0
            var dataPtr: UnsafeMutablePointer<CChar>?
            if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                           totalLengthOut: &totalLength, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
               let dataPtr, lengthAtOffset >= n * MemoryLayout<Float>.size {
                dataPtr.withMemoryRebound(to: Float.self, capacity: n) { fptr in
                    samples.append(contentsOf: UnsafeBufferPointer(start: fptr, count: n))
                }
            } else {
                let start = samples.count
                samples.append(contentsOf: repeatElement(0, count: n))
                samples.withUnsafeMutableBytes { buf in
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * MemoryLayout<Float>.size,
                                                   destination: buf.baseAddress! + start * MemoryLayout<Float>.size)
                }
            }
        }
        if reader.status == .failed { throw BeatError.unreadable(reader.error?.localizedDescription ?? "?") }
        if samples.isEmpty { throw BeatError.noAudio }
        return samples
    }

    static func analyze(samples x: [Float], sampleRate sr: Double) -> BeatInfo {
        guard sr.isFinite, sr > 0 else { return BeatInfo(duration: 0, bpm: 0, beats: [], peaks: []) }
        let n = x.count
        let duration = Double(n) / sr

        // Loudness envelope for picking the loudest stretch.
        let peakCount = 480
        var peaks = [Double](repeating: 0, count: peakCount)
        x.withUnsafeBufferPointer { p in
            for i in 0..<peakCount {
                let a = i * n / peakCount, b = (i + 1) * n / peakCount
                guard b > a else { continue }
                var m: Float = 0
                vDSP_maxmgv(p.baseAddress! + a, 4, &m, vDSP_Length((b - a + 3) / 4))
                peaks[i] = Double(m)
            }
        }
        let gmax = max(1e-6, peaks.max() ?? 0)
        peaks = peaks.map { ($0 / gmax * 100).rounded() / 100 }

        let empty = BeatInfo(duration: duration, bpm: 0, beats: [], peaks: peaks)
        guard n >= win else { return empty }
        let env = onsetEnvelope(x, rate: sr)
        let fps = sr / Double(hop)
        guard let period = dominantPeriod(env, fps: fps) else { return empty }
        let path = track(env, period: period)
        guard path.count >= 3 else { return empty }

        // Frames start at sample f * hop - win/2. A transient enters the Hann
        // window ahead of its centre. Date the flux half a hop before the trailing edge.
        let latency = Double(win / 2 - hop / 2) / sr
        let beats = path.map { min(duration, ((Double($0) / fps + latency) * 1000).rounded() / 1000) }
        // Average over multiple beats to remove hop quantization (one hop can
        // represent several BPM). The median span is robust to local tempo changes.
        let span = min(16, path.count - 1)
        let spans = (span..<path.count).map { path[$0] - path[$0 - span] }.sorted()
        let typical = Double(spans[spans.count / 2] + spans[(spans.count - 1) / 2]) / 2
        let bpm = (600 * fps * Double(span) / typical).rounded() / 10
        return BeatInfo(duration: duration, bpm: bpm, beats: beats, peaks: peaks)
    }

    /// Sparse, area-normalized triangular filters on the Slaney mel scale.
    private struct MelFilter {
        let first: Int
        let weights: [Float]

        static func bank(rate: Double, count: Int) -> [MelFilter] {
            let step = log(6.4) / 27
            let nyquist = rate / 2
            let maxMel = nyquist <= 1000 ? nyquist * 0.015 : 15 + log(nyquist / 1000) / step
            let edges = (0..<(count + 2)).map { index -> Double in
                let mel = maxMel * Double(index) / Double(count + 1)
                return (mel <= 15 ? mel / 0.015 : 1000 * exp(step * (mel - 15))) * Double(win) / rate
            }
            return (0..<count).map { i in
                let lo = edges[i], mid = edges[i + 1], hi = edges[i + 2]
                let first = Int(ceil(lo)), end = min(win / 2 + 1, Int(ceil(hi)))
                let weights = (first..<end).map { bin in
                    Float(2 / (hi - lo) * min((Double(bin) - lo) / (mid - lo), (hi - Double(bin)) / (hi - mid)))
                }
                return MelFilter(first: first, weights: weights)
            }
        }
    }

    /// Median positive log-power change across mel bands. A broadband attack
    /// survives the median while a sustained vocal changing one harmonic does not.
    private static func onsetEnvelope(_ samples: [Float], rate: Double) -> [Float] {
        let bands = 128
        let filters = MelFilter.bank(rate: rate, count: bands)
        // Flatten sparse mel filter bank into contiguous arrays to avoid per-frame Swift Array bridging.
        var flatWeights: [Float] = []
        var filterMeta: [(band: Int, first: Int, offset: Int, count: Int)] = []
        filterMeta.reserveCapacity(bands)
        for (b, filter) in filters.enumerated() where !filter.weights.isEmpty {
            filterMeta.append((b, filter.first, flatWeights.count, filter.weights.count))
            flatWeights.append(contentsOf: filter.weights)
        }
        let frames = 1 + samples.count / hop
        let half = win / 2
        let logSize = vDSP_Length(win.trailingZeroBitCount)
        guard let fft = vDSP_create_fftsetup(logSize, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(fft) }
        var mel = [Float](repeating: 0, count: frames * bands)
        // Reuse FFT and power buffers for every column of the spectrogram.
        withUnsafeTemporaryAllocation(of: Float.self, capacity: win * 3 + half + 1) { scratch in
            let frame = scratch.baseAddress!, real = frame + win, imag = real + half
            let power = imag + half
            var split = DSPSplitComplex(realp: real, imagp: imag)
            let window = power + half + 1
            vDSP_hann_window(window, vDSP_Length(win), Int32(vDSP_HANN_DENORM))
            samples.withUnsafeBufferPointer { pcm in
                flatWeights.withUnsafeBufferPointer { wBuf in
                    let wBase = wBuf.baseAddress!
                    mel.withUnsafeMutableBufferPointer { spectrum in
                        for f in 0..<frames {
                            let start = f * hop - half
                            let lo = max(0, -start), end = min(win, samples.count - start)
                            if lo > 0 || end < win { vDSP_vclr(frame, 1, vDSP_Length(win)) }
                            vDSP_vmul(pcm.baseAddress! + (start + lo), 1, window + lo, 1,
                                      frame + lo, 1, vDSP_Length(end - lo))
                            frame.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                                vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                            }
                            vDSP_fft_zrip(fft, &split, 1, logSize, FFTDirection(kFFTDirection_Forward))
                            power[half] = imag[0] * imag[0]
                            imag[0] = 0
                            vDSP_zvmags(&split, 1, power, 1, vDSP_Length(half))
                            let column = spectrum.baseAddress! + f * bands
                            for m in filterMeta {
                                vDSP_dotpr(power + m.first, 1, wBase + m.offset, 1,
                                           column + m.band, vDSP_Length(m.count))
                            }
                        }
                    }
                }
            }
        }

        var env = [Float](repeating: 0, count: frames)
        mel.withUnsafeMutableBufferPointer { buffer in
            let data = buffer.baseAddress!
            var peak: Float = 0
            vDSP_maxv(data, 1, &peak, vDSP_Length(buffer.count))
            var floor = max(1e-10, peak * 1e-8) // 80 dB dynamic range
            vDSP_vthr(data, 1, &floor, data, 1, vDSP_Length(buffer.count))
            var size = Int32(buffer.count)
            vvlogf(data, data, &size)
            withUnsafeTemporaryAllocation(of: Float.self, capacity: bands) { delta in
                let diff = delta.baseAddress!
                for f in 1..<frames {
                    let current = data + f * bands
                    vDSP_vsub(current - bands, 1, current, 1, diff, 1, vDSP_Length(bands))
                    vDSP_vsort(diff, vDSP_Length(bands), 1)
                    env[f] = (max(0, diff[bands / 2 - 1]) + max(0, diff[bands / 2])) / 2
                }
            }
        }
        return env
    }

    /// Average normalized local autocorrelations so a loud chorus alone cannot
    /// choose double or half time for the whole track. Use a broad 120 BPM prior.
    private static func dominantPeriod(_ env: [Float], fps: Double) -> Int? {
        let size = min(env.count, max(3, Int(8 * fps)))
        let lo = max(2, Int(ceil(60 * fps / 240)))
        let hi = min(size - 1, Int(ceil(60 * fps / 40)))
        guard lo <= hi else { return nil }
        var window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
        var sums = [Double](repeating: 0, count: hi + 1)
        let padding = Array(repeating: Float(0), count: size / 2)
        let padded = padding + env + padding
        padded.withUnsafeBufferPointer { source in
            withUnsafeTemporaryAllocation(of: Float.self, capacity: size) { temp in
                let block = temp.baseAddress!
                for start in stride(from: 0, to: env.count, by: max(1, size / 8)) {
                    vDSP_vmul(source.baseAddress! + start, 1, window, 1, block, 1, vDSP_Length(size))
                    var energy: Float = 0
                    vDSP_svesq(block, 1, &energy, vDSP_Length(size))
                    guard energy > 0 else { continue }
                    for lag in lo...hi {
                        var r: Float = 0
                        vDSP_dotpr(block, 1, block + lag, 1, &r, vDSP_Length(size - lag))
                        sums[lag] += Double(r / energy)
                    }
                }
            }
        }
        for lag in lo...hi {
            let octaves = log2(60 * fps / Double(lag) / 120)
            sums[lag] *= exp(-0.5 * octaves * octaves)
        }
        guard let lag = (lo...hi).max(by: { sums[$0] < sums[$1] }), sums[lag] > 0 else { return nil }
        return lag
    }

    /// Ellis beat tracking. A frame inherits the strongest preceding path, with
    /// a quadratic penalty in log inter-beat interval. Only the interval is
    /// constrained; the phase can migrate over the length of the song.
    private static func track(_ env: [Float], period: Int) -> [Int] {
        var mean: Float = 0, deviation: Float = 0
        vDSP_normalize(env, 1, nil, 1, &mean, &deviation, vDSP_Length(env.count))
        guard deviation > 0 else { return [] }
        let sigma = Double(period) / 32
        let radius = Int(ceil(4 * sigma))
        let kernel = (-radius...radius).map { Float(exp(-0.5 * pow(Double($0) / sigma, 2))) / deviation }
        let pad = Array(repeating: Float(0), count: radius)
        let padded = pad + env + pad
        var local = [Float](repeating: 0, count: env.count)
        vDSP_conv(padded, 1, kernel, 1, &local, 1, vDSP_Length(env.count), vDSP_Length(kernel.count))

        let shortest = max(1, period / 2), longest = period * 2
        // Reversed for a contiguous vector add against predecessor scores.
        let penalties = (shortest...longest).reversed().map { Float(-100 * pow(log(Double($0) / Double(period)), 2)) }
        var links = Array(repeating: -1, count: env.count)
        var total = local
        penalties.withUnsafeBufferPointer { weights in
            total.withUnsafeMutableBufferPointer { scores in
                withUnsafeTemporaryAllocation(of: Float.self, capacity: penalties.count) { scratch in
                    let choices = scratch.baseAddress!
                    for i in shortest..<env.count {
                        let first = max(0, i - longest)
                        let n = vDSP_Length(i - shortest - first + 1)
                        vDSP_vadd(scores.baseAddress! + first, 1, weights.baseAddress! + (penalties.count - Int(n)), 1, choices, 1, n)
                        var best: Float = 0, offset: vDSP_Length = 0
                        vDSP_maxvi(choices, 1, &best, &offset, n)
                        if best > 0 {
                            scores[i] += best
                            links[i] = first + Int(offset)
                        }
                    }
                }
            }
        }
        guard var tail = total.indices.max(by: { total[$0] < total[$1] }) else { return [] }
        var path: [Int] = []
        while tail >= 0 {
            path.append(tail)
            tail = links[tail]
        }
        // Remove unsupported predictions before the first and after the last attack.
        let threshold = 0.5 * sqrt(path.reduce(0) { $0 + local[$1] * local[$1] } / Float(path.count))
        guard let end = path.firstIndex(where: { local[$0] > threshold }),
              let begin = path.lastIndex(where: { local[$0] > threshold }) else { return [] }
        return Array(path[end...begin].reversed())
    }
}
