import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

struct FilmGrade: Codable, Hashable {
    var stock: String?
    var lo: [Double]
    var hi: [Double]
    var gamma: [Double]
    var out: [Double]
    var sat: Double
    /// Switched off back when 调整 still had its switch: kept, not applied.
    var off: Bool?

    var isOn: Bool { off != true }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stock = try c.decodeIfPresent(String.self, forKey: .stock)
        lo = try c.decode([Double].self, forKey: .lo)
        hi = try c.decode([Double].self, forKey: .hi)
        gamma = try c.decodeIfPresent([Double].self, forKey: .gamma) ?? [1, 1, 1]
        out = try c.decodeIfPresent([Double].self, forKey: .out) ?? [0, 1]
        sat = try c.decodeIfPresent(Double.self, forKey: .sat) ?? 1
        off = try c.decodeIfPresent(Bool.self, forKey: .off)
        guard lo.count == 3, hi.count == 3, gamma.count == 3, out.count == 2 else {
            throw DecodingError.dataCorruptedError(forKey: .lo, in: c, debugDescription: "a film grade needs three channels")
        }
    }

    private func curve(_ channel: Int, _ v: Double) -> Double {
        let span = max(1e-6, hi[channel] - lo[channel])
        let x = pow(min(1, max(0, (v - lo[channel]) / span)), gamma[channel])
        return out[0] + x * (out[1] - out[0])
    }

    private func saturated(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        guard abs(sat - 1) > 1e-3 else { return (r, g, b) }
        let l = 0.299 * r + 0.587 * g + 0.114 * b
        func s(_ v: Double) -> Double { min(1, max(0, l + sat * (v - l))) }
        return (s(r), s(g), s(b))
    }

    /// Cache key: the numbers that change pixels.
    var key: String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in (lo + hi + gamma + out + [sat]).map({ String(format: "%.5f", $0) }).joined(separator: ",").utf8 {
            h ^= UInt64(b)
            h = h &* 0x100_0000_01b3
        }
        return String(String(h, radix: 16).prefix(10))
    }

    private static let cubeSize = 64
    private static let lock = NSLock()
    private static var cubes: [String: Data] = [:]

    /// RGBA float cube for CIColorCubeWithColorSpace: red changes fastest, then green, then blue.
    private func cubeData() -> Data {
        let k = key
        Self.lock.lock()
        defer { Self.lock.unlock() }
        if let hit = Self.cubes[k] { return hit }
        let n = Self.cubeSize
        let grid = (0..<n).map { Double($0) / Double(n - 1) }
        let r = grid.map { curve(0, $0) }, g = grid.map { curve(1, $0) }, b = grid.map { curve(2, $0) }
        var values = [Float](repeating: 1, count: n * n * n * 4)
        var i = 0
        for bi in 0..<n {
            for gi in 0..<n {
                for ri in 0..<n {
                    let c = saturated(r[ri], g[gi], b[bi])
                    values[i] = Float(c.0); values[i + 1] = Float(c.1); values[i + 2] = Float(c.2)
                    i += 4
                }
            }
        }
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        Self.cubes[k] = data
        return data
    }

    func apply(to image: CIImage) -> CIImage {
        let f = CIFilter.colorCubeWithColorSpace()
        f.inputImage = image
        f.cubeDimension = Float(Self.cubeSize)
        f.cubeData = cubeData()
        f.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        return f.outputImage?.cropped(to: image.extent) ?? image
    }
}
