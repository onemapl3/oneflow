import Foundation

struct ParallelFetch {
    let session: URLSession
    /// The request for a path under the relay (credentials and timeout already on it).
    let request: @Sendable (String) throws -> URLRequest
    /// Throws for a status that is not a success; `HostFailure(404…)` ends the job, anything else is tried again later.
    let check: @Sendable (URLResponse) throws -> Void
    var slots = 8
    var chunk = 4 << 20
    var attempts = 3
    /// Seconds to wait before try number `n` (1, 2…) of one request.
    var delay: @Sendable (Int) -> Double = { Double($0) }
    /// Asked before each request: false once this inbox was switched off.
    var wanted: @Sendable () async -> Bool = { true }

    /// `names` of job `job` into `folder`; a file that is there already is left alone.
    func fetch(job: String, names: [String], into folder: URL) async throws {
        let gate = Gate(slots)
        // Videos first: they are the long ones, the photos fill in the gaps.
        let order = names.sorted { ($0.hasSuffix(".mov") ? 0 : 1, $0) < ($1.hasSuffix(".mov") ? 0 : 1, $1) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for name in order {
                let local = folder.appending(path: name)
                if FileManager.default.fileExists(atPath: local.path) { continue }
                group.addTask { try await fetchFile(path: "jobs/\(job)/files/\(name)", to: local, ranged: name.hasSuffix(".mov"), gate: gate) }
            }
            try await group.waitForAll()
        }
    }

    private func fetchFile(path: String, to local: URL, ranged: Bool, gate: Gate) async throws {
        let part = local.appendingPathExtension("part")
        let note = ChunkNote(part.appendingPathExtension("map"))
        // What an earlier try left: the same size and chunk size, and the chunks that were written. They are not fetched again.
        let resumed = ranged ? note.load(chunk: chunk, fileExists: FileManager.default.fileExists(atPath: part.path)) : nil
        if resumed == nil {
            try? FileManager.default.removeItem(at: part)
            note.clear()
        }
        let fd = open(part.path, O_WRONLY | O_CREAT, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var closed = false
        defer { if !closed { close(fd) } }
        do {
            var size: Int
            if let resumed {
                size = resumed
            } else {
                let (first, total) = try await piece(path, range: ranged ? 0 ..< chunk : nil, gate: gate)
                size = total ?? first.count
                if ftruncate(fd, off_t(size)) != 0 { throw CocoaError(.fileWriteUnknown) }
                try write(first, at: 0, to: fd)
                // A relay that does not do ranges sent all of it: nothing more to fetch.
                if total != nil { note.start(size: size, chunk: chunk, firstDone: 0) }
            }
            if ranged && note.active {
                let missing = (0 ..< (size + chunk - 1) / chunk).filter { !note.isDone($0) }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for index in missing {
                        let start = index * chunk, end = min(size, start + chunk)
                        group.addTask {
                            let (data, _) = try await piece(path, range: start ..< end, gate: gate)
                            guard data.count == end - start else { throw URLError(.networkConnectionLost) }
                            try write(data, at: start, to: fd)
                            note.finish(index)
                        }
                    }
                    try await group.waitForAll()
                }
            }
            closed = true
            guard close(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try FileManager.default.moveItem(at: part, to: local)
            note.clear()
        } catch {
            // A video keeps what it has (the .part file and its note) for the next try; a photo starts again.
            if !(ranged && note.active) { try? FileManager.default.removeItem(at: part) }
            throw error
        }
    }

    /// One request, tried again after a dropped connection or a busy server. Gives back the body and, for a range that
    /// the relay honoured (206), the whole file's size; a 200 is the whole file.
    private func piece(_ path: String, range: Range<Int>?, gate: Gate) async throws -> (Data, Int?) {
        var failure: Error = URLError(.unknown)
        for attempt in 0 ..< attempts {
            if attempt > 0 { try await Task.sleep(for: .seconds(delay(attempt))) }
            await gate.enter()
            defer { Task { await gate.leave() } }
            guard await wanted() else { throw CancellationError() }
            try Task.checkCancellation()
            do {
                var r = try request(path)
                if let range { r.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range") }
                let (data, response) = try await session.data(for: r)
                let http = response as? HTTPURLResponse
                if http?.statusCode == 206 {
                    // "bytes 0-4194303/10100675"
                    let value = http?.value(forHTTPHeaderField: "Content-Range") ?? ""
                    guard let total = value.split(separator: "/").last.flatMap({ Int($0) }),
                          let range, data.count == min(total, range.upperBound) - range.lowerBound else {
                        throw URLError(.badServerResponse)
                    }
                    return (data, total)
                }
                try check(response)
                if let range, range.lowerBound > 0 { throw URLError(.badServerResponse) }  // asked for the middle, got everything
                return (data, nil)
            } catch let error as URLError {
                if Task.isCancelled { throw CancellationError() }
                failure = error
            } catch let error as HostFailure where error.status >= 500 || error.status == 429 {
                failure = error
            }
        }
        throw failure
    }

    private func write(_ data: Data, at offset: Int, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = pwrite(fd, raw.baseAddress! + done, raw.count - done, off_t(offset + done))
                guard n > 0 else { throw CocoaError(.fileWriteUnknown) }
                done += n
            }
        }
    }

    /// Which chunks of one video are written into its `.part` file, kept in a small file beside it so a try that ended
    /// half way (the connection was cut for longer than the retries last, the App was closed) goes on from there.
    private final class ChunkNote: @unchecked Sendable {
        private struct Saved: Codable { var size: Int; var chunk: Int; var done: [Int] }
        private let url: URL
        private let lock = NSLock()
        private var saved: Saved?

        init(_ url: URL) { self.url = url }

        var active: Bool { lock.withLock { saved != nil } }

        /// The file's size when a note matching this chunk size and a `.part` file are there.
        func load(chunk: Int, fileExists: Bool) -> Int? {
            guard fileExists, let data = try? Data(contentsOf: url), let note = try? JSONDecoder().decode(Saved.self, from: data),
                  note.chunk == chunk, note.size > 0 else { return nil }
            lock.withLock { saved = note }
            return note.size
        }

        func start(size: Int, chunk: Int, firstDone: Int) {
            lock.withLock {
                saved = Saved(size: size, chunk: chunk, done: [firstDone])
                persist()
            }
        }

        func isDone(_ index: Int) -> Bool { lock.withLock { saved?.done.contains(index) ?? false } }

        func finish(_ index: Int) {
            lock.withLock {
                if saved?.done.contains(index) == false { saved?.done.append(index) }
                persist()
            }
        }

        func clear() {
            lock.withLock { saved = nil }
            try? FileManager.default.removeItem(at: url)
        }

        /// Held under `lock`, so a later note is never overwritten by an earlier one.
        private func persist() {
            if let saved, let data = try? JSONEncoder().encode(saved) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// At most `n` requests in flight, for all the files together.
    private actor Gate {
        private var free: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []
        init(_ n: Int) { free = max(1, n) }
        func enter() async {
            if free > 0 { free -= 1; return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func leave() {
            if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
        }
    }
}
