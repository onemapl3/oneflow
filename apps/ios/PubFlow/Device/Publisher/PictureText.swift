import UIKit
import Vision

enum PictureText {
    static func lines(_ picture: Data) async -> [String] {
        guard let image = UIImage(data: picture)?.cgImage else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        }.value
    }

    /// Each line with where it is, in parts of the picture (0 to 1 from the top left): for `ScriptSession.tapText`.
    static func boxes(_ picture: Data) async -> [(text: String, box: CGRect)] {
        guard let image = UIImage(data: picture)?.cgImage else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { o -> (text: String, box: CGRect)? in
                guard let text = o.topCandidates(1).first?.string, !text.isEmpty else { return nil }
                let b = o.boundingBox
                return (text, CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
            }
        }.value
    }

    /// The picture shows one of `wanted` and none of `others` (as ScreenRead.normal compares).
    static func shows(_ picture: Data, _ wanted: [String], not others: [String]) async -> Bool {
        let read = await lines(picture).map(ScreenRead.normal)
        let has = { (labels: [String]) in labels.map(ScreenRead.normal).contains { l in read.contains { $0.contains(l) } } }
        return has(wanted) && !has(others)
    }

    /// The latest screenshot of the session (the read's own, else a fresh one, noted in the record with `why`).
    @MainActor static func screen(_ s: ScriptSession, _ why: String) async -> Data? {
        if let jpeg = s.currentJPEG { return jpeg }
        return await s.shot(why)
    }
}
