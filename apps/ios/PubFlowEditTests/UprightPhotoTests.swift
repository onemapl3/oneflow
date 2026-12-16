import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PubFlow

final class UprightPhotoTests: XCTestCase {
    private struct Fixture: Decodable {
        let file: String
        let levelBy: Double?
    }

    func testRealPhotos() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PF_UPRIGHT_FIXTURES"] else {
            throw XCTSkip("Use scripts/upright-photo-check.sh to supply the private fixtures")
        }
        let manifest = URL(fileURLWithPath: path)
        let fixtures = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: manifest))
        let shots = URL(fileURLWithPath: try XCTUnwrap(env["PUBFLOW_SHOTS"]), isDirectory: true)
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        XCTAssertTrue(fixtures.contains { $0.levelBy != nil })
        XCTAssertTrue(fixtures.contains { $0.levelBy == nil })

        var stats = [String]()
        for fixture in fixtures {
            let url = manifest.deletingLastPathComponent().appendingPathComponent(fixture.file)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let photo = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
            ] as CFDictionary))
            let name = url.deletingPathExtension().lastPathComponent
            if let levelBy = fixture.levelBy {
                let leveled = rotated(photo, degrees: levelBy)
                try save(leveled, to: shots.appendingPathComponent("\(name)-level.png"))
                let aligned = Upright.detect(leveled, geo: Geo())
                let isLevel = aligned == Upright()
                stats.append("\(name)\t0\t\(describe(aligned))\t\(isLevel ? "PASS" : "FAIL")")
                XCTAssertTrue(isLevel, "\(name): expected already level, got \(describe(aligned))")
                for angle in [-6.0, -4, -3, -2, 2, 3, 4, 6] {
                    let tilted = rotated(leveled, degrees: angle)
                    let result = Upright.detect(tilted, geo: Geo())
                    let residual = abs(angle + (result?.angle ?? 0))
                    let pass = result != nil && residual < 0.5
                    stats.append("\(name)\t\(angle)\t\(describe(result))\t\(pass ? "PASS" : "FAIL")\t\(String(format: "%.2f", residual))")
                    XCTAssertTrue(pass, "\(name) \(angle)°: \(describe(result)), residual \(residual)°")
                    if angle == 4 {
                        var geo = Geo()
                        geo.upright = result ?? Upright()
                        try save(tilted, to: shots.appendingPathComponent("\(name)-tilted.png"))
                        let output = Output.prepared(SourcePhoto(image: tilted, facts: PhotoFacts()), geo: geo)
                        try save(output, to: shots.appendingPathComponent("\(name)-auto.png"))
                    }
                }
            } else {
                try save(photo, to: shots.appendingPathComponent("\(name)-no-line.png"))
                let result = Upright.detect(photo, geo: Geo())
                stats.append("\(name)\tno-line\t\(describe(result))\t\(result == nil ? "PASS" : "FAIL")")
                XCTAssertNil(result, "\(name): expected no usable line, got \(describe(result))")
            }
        }
        try (["photo\tadded_degrees\tdetected_angle,vertical,horizontal\tresult\tresidual_degrees"] + stats)
            .joined(separator: "\n").appending("\n")
            .write(to: shots.appendingPathComponent("results.tsv"), atomically: true, encoding: .utf8)
    }

    private func describe(_ result: Upright?) -> String {
        result.map { "\($0.angle),\($0.vertical),\($0.horizontal)" } ?? "no-line"
    }

    private func rotated(_ photo: CGImage, degrees: Double) -> CGImage {
        guard degrees != 0 else { return photo }
        return Edits.cgImage(Upright(angle: degrees).project(CIImage(cgImage: photo)))!
    }

    private func save(_ photo: CGImage, to url: URL) throws {
        let image = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(image, photo, nil)
        XCTAssertTrue(CGImageDestinationFinalize(image))
    }
}
