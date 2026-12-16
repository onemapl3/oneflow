import UIKit

enum AccountPhoto {
    static let side: CGFloat = 96

    /// WeChat 我: the avatar is the one picture left of the nickname, on the page's plain background. What differs from that
    /// background in the strip left of the nickname and ID line is taken, if it is about square.
    static func weChat(_ picture: Data, screen r: ScreenRead, name: CGRect, id: CGRect) -> String? {
        guard let (cg, scale) = decode(picture, r) else { return nil }
        let x0 = max(0, name.minX - 150), y0 = max(0, name.minY - 50)
        let area = CGRect(x: x0, y: y0, width: name.minX - 4 - x0, height: id.maxY + 50 - y0)
        guard area.width > 30, let box = foreground(cg, in: pixels(area, scale)) else { return nil }
        let minSide = 30 * scale
        guard box.width >= minSide, box.height >= minSide, (0.7...1.4).contains(box.width / box.height) else { return nil }
        return jpeg(cg, box)
    }

    static func xhs(_ picture: Data, screen r: ScreenRead, name: CGRect) -> String? {
        guard let (cg, scale) = decode(picture, r) else { return nil }
        let center = CGPoint(x: name.minX - 57, y: name.minY + 32)
        let box = pixels(CGRect(x: center.x - 38, y: center.y - 38, width: 76, height: 76), scale)
        guard box.minX >= 0, box.minY >= 0, box.maxX <= CGFloat(cg.width), box.maxY <= CGFloat(cg.height) else { return nil }
        return jpeg(cg, box)
    }

    /// The screenshot and how many of its pixels make one screen point: the frames are in points, the screenshot is the
    /// device's own pixels (the widest element reaches the right edge of the screen or nearly).
    private static func decode(_ picture: Data, _ r: ScreenRead) -> (CGImage, CGFloat)? {
        guard let cg = UIImage(data: picture)?.cgImage, let widest = r.elements.map(\.frame.maxX).max(), widest > 100 else { return nil }
        let scale = min(3, max(1, (CGFloat(cg.width) / widest).rounded(.down)))
        return (cg, scale)
    }

    private static func pixels(_ rect: CGRect, _ scale: CGFloat) -> CGRect {
        CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
    }

    /// The box around what differs from the background (the strip's top left corner) inside `area`, in image pixels.
    private static func foreground(_ cg: CGImage, in area: CGRect) -> CGRect? {
        let area = area.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard !area.isNull, let part = cg.cropping(to: area) else { return nil }
        let w = part.width, h = part.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        let bg = (Int(data[0]), Int(data[1]), Int(data[2]))
        var minX = w, minY = h, maxX = -1, maxY = -1, count = 0
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let d = abs(Int(data[i]) - bg.0) + abs(Int(data[i + 1]) - bg.1) + abs(Int(data[i + 2]) - bg.2)
                guard d > 60 else { continue }
                count += 1
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard count >= 200, maxX > minX, maxY > minY else { return nil }
        // The bitmap's rows run top down as the screenshot's do.
        return CGRect(x: area.minX + CGFloat(minX), y: area.minY + CGFloat(minY),
                      width: CGFloat(maxX - minX + 1), height: CGFloat(maxY - minY + 1))
    }

    private static func jpeg(_ cg: CGImage, _ box: CGRect) -> String? {
        guard let part = cg.cropping(to: box) else { return nil }
        let scale = min(1, side / CGFloat(max(part.width, part.height)))
        let size = CGSize(width: max(1, (CGFloat(part.width) * scale).rounded()), height: max(1, (CGFloat(part.height) * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: part).draw(in: CGRect(origin: .zero, size: size))
        }
        return image.jpegData(compressionQuality: 0.78)?.base64EncodedString()
    }
}
