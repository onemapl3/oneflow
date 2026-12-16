import Foundation

/// Exists only on the sending device, from the first image PUT until just before the manifest POST.
/// A fresh process can then identify an interrupted upload even while the relay is unreachable.
enum PhotoUploadReceipt {
    private static func file(_ job: String) -> URL? {
        guard UUID(uuidString: job) != nil else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("OneFlowPhotoUploads").appendingPathComponent(job + ".json")
    }

    static func write(_ pending: [Int], job: String) throws {
        guard let url = file(job) else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(pending).write(to: url, options: .atomic)
    }

    static func read(_ job: String) -> [Int]? {
        guard let url = file(job), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([Int].self, from: data)
    }

    static func clear(_ job: String) throws {
        guard let url = file(job) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }
}
