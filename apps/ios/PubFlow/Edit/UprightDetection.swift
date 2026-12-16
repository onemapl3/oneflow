import CoreImage

extension Upright {
    static func detect(_ source: CGImage, geo: Geo) -> Upright? {
        let oriented = Edits.orient(CIImage(cgImage: source), rot: geo.rot, flipH: geo.flipH == true)
        let longestSide = max(oriented.extent.width, oriented.extent.height)
        let sizes = longestSide <= 480 ? [longestSide] : [384, 480, 560, 640, 768, 960].filter { $0 <= longestSide }
        let measurements = sizes.flatMap { measure(oriented, size: $0) }
        let structures = measurements.filter(\.structural)
        let consistentStructure = structures.contains { first in
            structures.contains { $0.size != first.size && abs($0.tilt - first.tilt) < 0.020 }
        }
        let detail = measurements.filter { $0.size >= 640 && $0.weight >= 0.18 }
        let consistentDetail = detail.contains { first in
            Set(detail.filter { abs($0.tilt - first.tilt) < 0.015 }.map(\.size)).count >= 3
        }
        let candidates = consistentStructure ? structures : (consistentDetail ? detail : measurements)
        let clusters = candidates.map { estimate in candidates.filter { abs($0.tilt - estimate.tilt) < 0.020 } }
        guard let agreeing = clusters.max(by: { confidence($0) < confidence($1) }), !agreeing.isEmpty else { return nil }
        let scaleCount = Set(agreeing.map(\.size)).count
        if sizes.count > 1, !agreeing.contains(where: \.structural) {
            if scaleCount == 1, !agreeing.contains(where: { $0.weight >= 0.40 }) { return nil }
            if scaleCount == 2, !agreeing.contains(where: { $0.weight >= 0.20 }) { return nil }
        }
        let weight = confidence(agreeing)
        let conflicting = clusters.filter { cluster in
            cluster.allSatisfy { candidate in agreeing.allSatisfy { abs(candidate.tilt - $0.tilt) > 0.030 } }
        }.map(confidence).max() ?? 0
        guard conflicting < weight * 0.80 else { return nil }
        let structural = agreeing.filter(\.structural)
        let preferred = !structural.isEmpty && confidence(structural) * 2 >= weight ? structural : agreeing
        let tilt = preferred.reduce(0.0) { $0 + $1.tilt * $1.weight } / confidence(preferred)
        let inliers = measurements.filter { abs($0.tilt - tilt) < 0.020 }
        func convergence(_ key: KeyPath<Measurement, Double>) -> Double {
            let estimates = inliers.filter { $0[keyPath: key] != 0 }
            guard !estimates.isEmpty else { return 0 }
            return estimates.reduce(0.0) { $0 + $1[keyPath: key] * $1.weight } / confidence(estimates)
        }
        let vertical = convergence(\.vertical), horizontal = convergence(\.horizontal)
        let ratio = oriented.extent.width / oriented.extent.height
        let depth = (vertical - tilt * horizontal / ratio) / (1 + tilt * tilt)
        let skew = horizontal + tilt * ratio * depth
        func units(_ amount: Double) -> Double {
            abs(amount) < 0.018 ? 0 : min(100, max(-100, (amount / scale).rounded()))
        }
        let degrees = atan(tilt) * 180 / .pi
        let tolerance = 0.45
        let level = candidates.filter { abs(atan($0.tilt) * 180 / .pi) < tolerance }
        let disputedSmallTilt = !consistentStructure && abs(degrees) < 1.5 && Set(level.map(\.size)).count >= 2
            && confidence(level) >= weight / 3
        return Upright(angle: abs(degrees) < tolerance || disputedSmallTilt ? 0 : (degrees * 10).rounded() / 10,
                       vertical: vertical == 0 ? 0 : units(depth), horizontal: horizontal == 0 ? 0 : units(skew))
    }

    private struct Measurement {
        let size: Double
        let tilt: Double
        let vertical: Double
        let horizontal: Double
        let weight: Double
        let structural: Bool
    }

    private static func confidence(_ cluster: [Measurement]) -> Double {
        cluster.reduce(0.0) { $0 + $1.weight }
    }

    private static func measure(_ image: CIImage, size: Double) -> [Measurement] {
        let factor = size / max(image.extent.width, image.extent.height)
        let oriented = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: factor])
        let input = oriented.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.4])
        let width = Int(oriented.extent.width), height = Int(oriented.extent.height)
        guard min(width, height) >= 64 else { return [] }
        var gray = [UInt8](repeating: 0, count: width * height)
        Edits.context.render(input, toBitmap: &gray, rowBytes: width, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                             format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        let edges = gradients(gray, width: width, height: height)
        let plumb = fit(edges, length: height, span: width, stride: width, vertical: true)
        let level = fit(edges, length: width, span: height, stride: width, vertical: false)
        var estimates = [Measurement]()
        if let plumb {
            estimates.append(Measurement(size: size, tilt: plumb.tilt, vertical: plumb.convergence, horizontal: 0,
                                         weight: plumb.weight * 2.8, structural: plumb.structural))
        }
        if let level {
            estimates.append(Measurement(size: size, tilt: level.tilt, vertical: 0, horizontal: level.convergence,
                                         weight: level.weight, structural: level.convergence != 0))
        }
        return estimates
    }

    private struct Gradient {
        var slope: Float = 0
        var strength: Int16 = 0
        var positive = false
    }

    private struct Line {
        let offset: Double
        let slope: Double
        let start: Int
        let end: Int
        let length: Double
        let weight: Double
    }

    private struct Estimate {
        let tilt: Double
        let convergence: Double
        let weight: Double
        var structural = false
    }

    private static func gradients(_ gray: [UInt8], width: Int, height: Int) -> [Gradient] {
        var gradients = [Gradient](repeating: Gradient(), count: gray.count)
        for row in 2..<(height - 2) {
            for column in 2..<(width - 2) {
                let center = row * width + column
                let above = center + width, below = center - width
                let across = Int(gray[above + 1]) - Int(gray[above - 1]) + Int(gray[below + 1]) - Int(gray[below - 1])
                    + 2 * (Int(gray[center + 1]) - Int(gray[center - 1]))
                let up = Int(gray[above + 1]) + 2 * Int(gray[above]) + Int(gray[above - 1])
                    - Int(gray[below + 1]) - 2 * Int(gray[below]) - Int(gray[below - 1])
                if abs(across) >= 16, abs(up) * 5 <= abs(across) * 3 {
                    gradients[center] = Gradient(slope: -Float(up) / Float(across), strength: Int16(abs(across)), positive: across > 0)
                } else if abs(up) >= 16, abs(across) * 5 <= abs(up) * 3 {
                    gradients[center] = Gradient(slope: -Float(across) / Float(up), strength: -Int16(abs(up)), positive: up > 0)
                }
            }
        }
        return gradients
    }

    private static func fit(_ gradients: [Gradient], length: Int, span: Int, stride: Int, vertical: Bool) -> Estimate? {
        let radius = 72, resolution: Float = 200
        let bins = (span + length) / 2 + 4
        let alongCenter = length / 2, acrossCenter = span / 2
        let alongStride = vertical ? stride : 1, acrossStride = vertical ? 1 : stride
        let inset = max(3, span / 100)
        var edges = [Gradient](repeating: Gradient(), count: length * span)
        var votes = [Int](repeating: 0, count: bins * (2 * radius + 1))
        for along in 3..<(length - 3) {
            let origin = along * alongStride
            for across in inset..<(span - inset) {
                let index = origin + across * acrossStride
                let gradient = gradients[index]
                let strength = vertical ? Int(gradient.strength) : -Int(gradient.strength)
                guard strength > 0 else { continue }
                let previous = vertical ? Int(gradients[index - acrossStride].strength) : -Int(gradients[index - acrossStride].strength)
                let next = vertical ? Int(gradients[index + acrossStride].strength) : -Int(gradients[index + acrossStride].strength)
                guard strength > previous, strength >= next else { continue }
                edges[along * span + across] = Gradient(slope: gradient.slope, strength: Int16(strength), positive: gradient.positive)
                let center = Int((gradient.slope * resolution).rounded())
                let first = max(-radius, center - 32), last = min(radius, center + 32)
                guard first <= last else { continue }
                let offset = Float(across - acrossCenter) / 2, position = Float(along - alongCenter) / (2 * resolution)
                let value = strength >= 96 ? 3 : strength >= 48 ? 2 : 1
                for tick in first...last {
                    let bin = Int((offset - Float(tick) * position).rounded()) + bins / 2
                    votes[(tick + radius) * bins + bin] += value
                }
            }
        }
        let peaks = votes.indices.filter { index in
            let bin = index % bins, angle = index / bins, vote = votes[index]
            return vote >= length / 7 && bin > 0 && bin + 1 < bins && vote >= votes[index - 1] && vote > votes[index + 1]
                && (angle == 0 || vote >= votes[index - bins]) && (angle == 2 * radius || vote > votes[index + bins])
        }.sorted { votes[$0] > votes[$1] }

        var proposed = [Line]()
        for peak in peaks.prefix(220) {
            let slope = Double(peak / bins - radius) / Double(resolution)
            let offset = Double((peak % bins - bins / 2) * 2)
            let segments = [true, false].compactMap {
                segment(edges, length: length, span: span, inset: inset, offset: offset, slope: slope, positive: $0)
            }
            if let line = segments.max(by: { $0.weight < $1.weight }) {
                proposed.append(line)
            }
        }
        var lines = [Line]()
        for line in proposed.sorted(by: { $0.weight > $1.weight }) {
            if lines.contains(where: { other in
                let overlap = min(other.end, line.end) - max(other.start, line.start)
                return overlap > 0 && abs(other.offset - line.offset) < Double(span) * 0.028 && abs(other.slope - line.slope) < 0.040
            }) { continue }
            lines.append(line)
        }
        let direction = vertical ? 1.0 : -1.0
        if let perspective = convergence(lines, length: length, span: span) {
            return Estimate(tilt: direction * perspective.tilt, convergence: perspective.convergence,
                            weight: perspective.weight, structural: true)
        }
        let candidates = lines.filter { abs($0.slope) < 0.24 }
        var best: Estimate?
        for lead in candidates {
            let neighbors = candidates.filter { line in
                abs(line.slope - lead.slope) < 0.018 && (abs(line.offset - lead.offset) > Double(span) * 0.048 ||
                    line.end < lead.start || lead.end < line.start)
            }.prefix(4)
            let evidence = lead.weight + neighbors.reduce(0.0) { $0 + $1.weight * 0.7 }
            let paired = neighbors.contains { other in
                let overlap = Double(min(lead.end, other.end) - max(lead.start, other.start)) / Double(length)
                return overlap > 0.085 && other.weight > lead.weight * 0.44
                    && abs(other.offset - lead.offset) > Double(span) * 0.05
            }
            let relative = evidence / Double(length * length)
            let confidence = relative * (vertical ? (paired ? 3 : 0.75) : 1)
            guard confidence > (best?.weight ?? 0), relative >= 0.023,
                  lead.length >= (vertical ? 0.20 : 0.39) || paired else { continue }
            let slope = (lead.slope * lead.weight + neighbors.reduce(0.0) { $0 + $1.slope * $1.weight * 0.7 }) / evidence
            best = Estimate(tilt: direction * slope, convergence: 0, weight: confidence, structural: vertical && paired)
        }
        if vertical, let best, let first = candidates.first,
           let second = candidates.first(where: { abs($0.offset - first.offset) > Double(span) * 0.12 }),
           first.offset * second.offset < 0, first.length > 0.17, second.length > 0.17,
           max(first.start, second.start) < min(first.end, second.end),
           second.weight >= first.weight * 0.68, abs(first.slope - second.slope) > 0.035,
           abs(first.slope - second.slope) < 0.080 {
            let central = (first.slope * second.offset - second.slope * first.offset) / (second.offset - first.offset)
            return Estimate(tilt: central, convergence: 0, weight: best.weight, structural: true)
        }
        if !vertical, let horizon = horizon(edges, length: length, span: span, peaks: peaks, bins: bins, radius: radius),
           horizon.weight > (best?.weight ?? 0) {
            return horizon
        }
        return best
    }

    private static func horizon(_ edges: [Gradient], length: Int, span: Int, peaks: [Int], bins: Int, radius: Int) -> Estimate? {
        var best: Estimate?
        for peak in peaks.prefix(80) {
            let slope = Double(peak / bins - radius) / 200
            let offset = Double((peak % bins - bins / 2) * 2)
            guard abs(slope) < 0.23 else { continue }
            for positive in [true, false] {
                var count = 0.0, totalAlong = 0.0, totalAcross = 0.0, squared = 0.0, product = 0.0
                var support = [Int](repeating: 0, count: 8)
                for along in 3..<(length - 3) {
                    let position = Double(along - length / 2)
                    let center = offset + slope * position
                    let predicted = Int(center.rounded()) + span / 2
                    guard predicted >= 4, predicted < span - 4 else { continue }
                    var nearest = 0.0, distance = 2.25
                    for across in (predicted - 2)...(predicted + 2) {
                        let edge = edges[along * span + across]
                        guard edge.strength >= 28, edge.positive == positive, abs(Double(edge.slope) - slope) < 0.28 else { continue }
                        let delta = abs(Double(across - span / 2) - center)
                        if delta < distance { distance = delta; nearest = Double(across - span / 2) }
                    }
                    guard distance < 2.25 else { continue }
                    support[along * 8 / length] += 1
                    count += 1
                    totalAlong += position; totalAcross += nearest
                    squared += position * position; product += position * nearest
                }
                let represented = support.filter { $0 > length / 30 }.count
                let coverage = count / Double(length)
                guard represented >= 5, coverage >= 0.30,
                      support.prefix(2).max()! >= length / 45, support.suffix(2).max()! >= length / 45 else { continue }
                let tilt = (product - totalAcross * totalAlong / count) / (squared - totalAlong * totalAlong / count)
                let confidence = coverage * coverage * 0.75
                if confidence > (best?.weight ?? 0) { best = Estimate(tilt: -tilt, convergence: 0, weight: confidence) }
            }
        }
        return best
    }

    private static func segment(_ edges: [Gradient], length: Int, span: Int, inset: Int, offset: Double, slope: Double,
                                positive: Bool) -> Line? {
        let alongCenter = length / 2, acrossCenter = span / 2
        var count = 0.0, totalAlong = 0.0, totalAcross = 0.0, squared = 0.0, product = 0.0, contrast = 0.0
        var first = 0, last = 0
        var best: Line?
        func keep() {
            let span = Double(last - first + 1)
            let coverage = count / span
            guard span >= Double(length) * 0.095, coverage >= 0.65 else { return }
            let refined = (product - totalAcross * totalAlong / count) / (squared - totalAlong * totalAlong / count)
            guard abs(refined - slope) < 0.028 else { return }
            let weight = span * span * coverage * min(1, contrast / (count * 120))
            if weight > (best?.weight ?? 0) {
                best = Line(offset: (totalAcross - refined * totalAlong) / count, slope: refined, start: first, end: last,
                            length: span / Double(length), weight: weight)
            }
        }
        let maxGap = 9
        for along in 3..<(length - 3) {
            let position = Double(along - alongCenter)
            let center = offset + slope * position
            let predicted = Int(center.rounded()) + acrossCenter
            let left = max(inset, predicted - 2), right = min(span - inset - 1, predicted + 2)
            guard left <= right else { continue }
            var nearest = 0.0, bestDistance = 1.65, strength = 0
            for across in left...right {
                let edge = edges[along * span + across]
                guard edge.strength > 0, edge.positive == positive, abs(Double(edge.slope) - slope) < 0.20 else { continue }
                let sample = Double(across - acrossCenter)
                let distance = abs(sample - center)
                if distance < bestDistance { nearest = sample; bestDistance = distance; strength = Int(edge.strength) }
            }
            guard strength > 0 else { continue }
            if count > 0, along - last > maxGap {
                keep()
                count = 0; totalAlong = 0; totalAcross = 0; squared = 0; product = 0; contrast = 0
            }
            if count == 0 { first = along }
            last = along
            count += 1
            totalAlong += position; totalAcross += nearest
            squared += position * position; product += position * nearest
            contrast += Double(strength)
        }
        if count > 0 { keep() }
        return best
    }

    private static func convergence(_ lines: [Line], length: Int, span: Int) -> Estimate? {
        let long = lines.filter { $0.length >= 0.33 }
        let total = long.reduce(0.0) { $0 + $1.weight }
        var best: Estimate?
        for left in long {
            for right in long where right.offset - left.offset >= Double(span) * 0.35 {
                let rate = (right.slope - left.slope) / (right.offset - left.offset)
                let tilt = left.slope - rate * left.offset
                let amount = rate * Double(length) / 2
                guard abs(tilt) < 0.26, (0.024...0.28).contains(abs(amount)), left.offset < 0, right.offset > 0 else { continue }
                let support = long.filter { abs($0.slope - tilt - rate * $0.offset) < 0.013 }
                guard support.contains(where: { $0.offset - left.offset > Double(span) * 0.10 &&
                    right.offset - $0.offset > Double(span) * 0.10 }) || min(left.length, right.length) > 0.67 else { continue }
                let weight = support.reduce(0.0) { $0 + $1.weight }
                guard weight > (best?.weight ?? 0), weight > total * 0.75 else { continue }
                best = Estimate(tilt: tilt, convergence: amount, weight: weight)
            }
        }
        return best.map { Estimate(tilt: $0.tilt, convergence: $0.convergence, weight: $0.weight / Double(length * length)) }
    }
}
