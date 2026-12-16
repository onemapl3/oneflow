import Foundation

/// All file transfers in this process share the same four CloudKit asset slots.
private actor ChunkSlots {
    static let shared = ChunkSlots()
    static let limit = 4
    private var available = limit
    private var waiting: [(UUID, CheckedContinuation<Void, Error>)] = []

    func run(_ work: @Sendable () async throws -> Void) async throws {
        if available > 0 {
            available -= 1
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { waiting.append((id, $0)) }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }
        defer {
            if waiting.isEmpty { available += 1 }
            else { waiting.removeFirst().1.resume() }
        }
        try Task.checkCancellation()
        try await work()
    }

    private func cancel(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.0 == id }) {
            waiting.remove(at: index).1.resume(throwing: CancellationError())
        }
    }
}

enum CloudChunks {
    /// Only a window of indices is scheduled, even for a very large movie.
    static func transfer<S: Sequence>(_ chunks: S, work: @escaping @Sendable (S.Element) async throws -> Void) async throws where S.Element: Sendable {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var active = 0
            for chunk in chunks {
                if active == ChunkSlots.limit { try await group.next() }
                else { active += 1 }
                try Task.checkCancellation()
                group.addTask { try await ChunkSlots.shared.run { try await work(chunk) } }
            }
            try await group.waitForAll()
        }
    }

    static func retry(_ transfer: () async throws -> Void) async throws {
        for delay in [2, 6] {
            do { try await transfer(); return }
            catch MailboxError.network { try await Task.sleep(for: .seconds(delay)) }
        }
        try await transfer()
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 &&
            name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil
    }

    static func count(size: Int) -> Int {
        size > 0 ? (size - 1) / CloudWire.chunkSize + 1 : 1
    }

    static func size(of url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize else { throw CocoaError(.fileReadUnknown) }
        return size
    }

    static func length(size: Int, index: Int) -> Int {
        min(CloudWire.chunkSize, size - index * CloudWire.chunkSize)
    }
}
