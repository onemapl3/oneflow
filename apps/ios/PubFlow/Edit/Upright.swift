import CoreImage
import simd

enum GeometryAxis: String, CaseIterable {
    case straighten, vertical, horizontal

    var title: String {
        switch self {
        case .straighten: return "拉直"
        case .vertical: return "垂直"
        case .horizontal: return "水平"
        }
    }

    var range: ClosedRange<Double> { self == .straighten ? -45...45 : -100...100 }
    var step: Double { self == .straighten ? 0.1 : 1 }
}

extension Geo {
    var hasPerspective: Bool { (vertical ?? 0) != 0 || (horizontal ?? 0) != 0 }
    var canvasAngle: Double { hasPerspective ? 0 : straighten }
    var projection: Upright? { hasPerspective ? upright : nil }

    var upright: Upright {
        get { Upright(angle: straighten, vertical: vertical ?? 0, horizontal: horizontal ?? 0) }
        set {
            self[.straighten] = newValue.angle
            self[.vertical] = newValue.vertical
            self[.horizontal] = newValue.horizontal
        }
    }

    subscript(axis: GeometryAxis) -> Double {
        get {
            switch axis {
            case .straighten: return straighten
            case .vertical: return vertical ?? 0
            case .horizontal: return horizontal ?? 0
            }
        }
        set {
            let value = min(axis.range.upperBound, max(axis.range.lowerBound, newValue))
            switch axis {
            case .straighten: straighten = value
            case .vertical: vertical = value == 0 ? nil : value
            case .horizontal: horizontal = value == 0 ? nil : value
            }
        }
    }
}

struct Upright: Equatable {
    var angle = 0.0
    var vertical = 0.0
    var horizontal = 0.0
    static let scale = 0.003

    func project(_ image: CIImage) -> CIImage {
        let bounds = image.extent
        let ratio = bounds.width / bounds.height
        let radians = angle * .pi / 180
        let cosine = cos(radians), sine = sin(radians)
        func corner(_ across: Double, _ down: Double) -> SIMD2<Double> {
            let depth = 1 + Self.scale * (min(100, max(-100, horizontal)) * across + min(100, max(-100, vertical)) * down)
            return SIMD2(cosine * across - sine * down / ratio, sine * across * ratio + cosine * down) / depth
        }
        let corners = [corner(-1, -1), corner(1, -1), corner(1, 1), corner(-1, 1)]
        let crop = Self.inscribedSquare(corners)
        let zoom = (1 + 2 / min(bounds.width, bounds.height)) / crop.z
        let points = corners.map { point in
            CIVector(x: bounds.midX + (point.x - crop.x) * zoom * bounds.width / 2,
                     y: bounds.midY - (point.y - crop.y) * zoom * bounds.height / 2)
        }
        return image.applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": points[0], "inputTopRight": points[1],
            "inputBottomRight": points[2], "inputBottomLeft": points[3],
        ]).cropped(to: bounds)
    }

    private static func inscribedSquare(_ corners: [SIMD2<Double>]) -> SIMD3<Double> {
        let planes = corners.indices.map { index in
            let start = corners[index]
            let edge = corners[(index + 1) % 4] - start
            let normal = SIMD2(edge.y, -edge.x)
            return SIMD3(normal, abs(normal.x) + abs(normal.y)) / dot(normal, start)
        }
        var best = SIMD3<Double>(0, 0, 1 / planes.map(\.z).max()!)
        for index in planes.indices {
            let matrix = double3x3(rows: [planes[index], planes[(index + 1) % 4], planes[(index + 2) % 4]])
            guard abs(matrix.determinant) > 1e-9 else { continue }
            let candidate = matrix.inverse * SIMD3<Double>(repeating: 1)
            if candidate.z > best.z + 1e-8, dot(planes[(index + 3) % 4], candidate) <= 1.00000001 {
                best = candidate
            }
        }
        for plane in planes {
            let normal = SIMD2(plane.x, plane.y)
            let closest = normal * ((1 - plane.z * best.z) / length_squared(normal))
            let candidate = SIMD3(closest, best.z)
            if length_squared(candidate) < length_squared(best), planes.allSatisfy({ dot($0, candidate) <= 1.00000001 }) {
                best = candidate
            }
        }
        return best
    }
}
