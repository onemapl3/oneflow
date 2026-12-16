import ImageIO
import UIKit

/// Rednote identifies circles by number only. Compare a cell's thumbnail
/// to the submitted file in sRGB, accounting for orientation and its square aspect-fill.
@MainActor
enum RecentThumbnail {
    /// How far one cell's thumbnail is from the file: the mean difference of the samples (0–255) and how many of them
    /// differ by more than 28.
    struct Score {
        let mean: Double, far: Int, count: Int
        var close: Bool { mean < 15 && far * 4 < count }
    }

    /// One cell's score against the file; nil when too little of it shows (under the 全部 bar or the chosen strip).
    static func cellScore(picture: Data, read: ScreenRead, circle: ScreenElement, expected: URL) -> Score? {
        scores(picture: picture, read: read, open: ScreenLabels.xhsOpenCircles(read), expected: expected).first { $0.circle == circle }?.score
    }

    private static func scores(picture: Data, read: ScreenRead, open: [ScreenElement], expected: URL) -> [(circle: ScreenElement, score: Score)] {
        guard let screen = UIImage(data: picture)?.cgImage, let photo = thumbnail(expected) else { return [] }
        let width = UIScreen.main.bounds.width
        let scale = CGFloat(screen.width) / width
        let numbered = read.elements.filter { $0.role == "Button" && Int($0.label) != nil }
        let xs = Set((open + numbered).map { Int($0.frame.midX.rounded()) }).sorted()
        let gaps = zip(xs, xs.dropFirst()).map { $1 - $0 }.filter { $0 >= 60 }
        guard let step = gaps.min() ?? open.first.map({ Int(($0.frame.maxX + 5).rounded()) }), step > 0 else { return [] }
        let columns = Int((width / CGFloat(step)).rounded())
        guard columns > 0, abs(width / CGFloat(columns) - CGFloat(step)) < 4 else { return [] }
        let pitch = width / CGFloat(columns)
        let top = read.first(ScreenLabels.xhsAllTab, roles: ["Button"])?.frame.maxY ?? 0
        let bottom = ScreenLabels.xhsPickerFloor(read) ?? CGFloat(screen.height) / scale
        return open.compactMap { circle in
            let left = floor(circle.frame.midX / pitch) * pitch
            let cell = CGRect(x: left, y: circle.frame.minY - 5, width: pitch - 2, height: pitch - 2)
            let patch = cell.insetBy(dx: cell.width * 0.16, dy: cell.height * 0.16)
                .intersection(CGRect(x: 0, y: top, width: width, height: max(0, bottom - top - 10)))
            guard patch.height >= cell.height * 0.30,
                  let score = score(screen: screen, photo: photo, cell: cell, patch: patch, scale: scale) else { return nil }
            return (circle, score)
        }
    }

    private static func thumbnail(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256
        ] as CFDictionary)
    }

    private static func score(screen: CGImage, photo: CGImage, cell: CGRect, patch: CGRect, scale: CGFloat) -> Score? {
        let side = CGFloat(min(photo.width, photo.height))
        let ratio = side / cell.width
        let reference = CGRect(x: (CGFloat(photo.width) - side) / 2 + (patch.minX - cell.minX) * ratio,
                               y: (CGFloat(photo.height) - side) / 2 + (patch.minY - cell.minY) * ratio,
                               width: patch.width * ratio, height: patch.height * ratio)
        guard let crop = screen.cropping(to: patch.applying(CGAffineTransform(scaleX: scale, y: scale)).integral),
              let expected = photo.cropping(to: reference.integral),
              let lhs = samples(crop), let rhs = samples(expected) else { return nil }
        let differences = lhs.indices.filter { $0 % 4 != 3 }.map { abs(Int(lhs[$0]) - Int(rhs[$0])) }
        let mean = Double(differences.reduce(0, +)) / Double(differences.count)
        return Score(mean: mean, far: differences.filter { $0 > 28 }.count, count: differences.count)
    }

    private static func samples(_ image: CGImage) -> [UInt8]? {
        // Downsample by area on both sides. A single interpolated point per bin
        // aliases detailed foliage differently in a grid image and its JPEG.
        let bins = 10, block = 8
        let width = bins * block
        guard let rgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: width, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: width))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var sums = [Int](repeating: 0, count: bins * bins * 4)
        for y in 0..<width {
            for x in 0..<width {
                let from = (y * width + x) * 4
                let to = ((y / block) * bins + x / block) * 4
                for c in 0..<3 { sums[to + c] += Int(pixels[from + c]) }
            }
        }
        return sums.map { UInt8($0 / (block * block)) }
    }
}
