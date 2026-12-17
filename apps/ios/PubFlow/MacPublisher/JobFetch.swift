import Foundation

/// The Mac 发布机 taking one job's files from the relay. A shared project's originals came over a slow line: one
/// file after another, each again from nothing after a drop, nothing said meanwhile, so after 10 minutes the relay gave
/// the job back as 「Mac 领了任务却没开始」 while the Mac was still fetching. Now a few files at a time, each going on from
/// the bytes it has (`Range`), the share of the job taken told as it grows (`beat`: the phone shows 「正在接收稿件 n%」),
/// the relay told the job goes on while bytes come (`keepAlive`). It ends early only when the relay ended the job, or
/// when nothing at all came for `stall` (said as such, before the relay's own 10 minutes run out).
struct JobFetch {
    let session: URLSession
    /// The request for a path under the relay (credentials and timeout already on it).
    let request: @Sendable (String) -> URLRequest
    var parallel = 4
    /// The share of the job's bytes taken, 0…100, each time it grows; 100 once every file is whole.
    var beat: @Sendable (Int) async -> Void = { _ in }
    /// Tells the relay the job goes on; false: the relay ended it (taken back on the phone, or settled).
    var keepAlive: @Sendable () async -> Bool = { true }
    /// How often the relay is told, while bytes come.
    var every: TimeInterval = 60
    var tick: TimeInterval = 3
    var stall: TimeInterval = 8 * 60
    /// Seconds before try number `n` (1, 2…) of one file after a drop.
    var delay: @Sendable (Int) -> Double = { n in min(30, 2 * Double(n)) }

    enum Failure: Error, Equatable {
        case ended
        case stalled(minutes: Int, percent: Int)
        case status(Int, String)
    }

    /// `names` of job `job` into `folder`; a file that is there whole already is left alone.
    func fetch(job: String, names: [String], into folder: URL) async throws {
        let meter = Meter(count: names.count)
        let stream = DownloadStream(configuration: session.configuration)
        defer { stream.invalidate() }
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await files(job: job, names: names, into: folder, meter: meter, stream: stream)
                return true
            }
            group.addTask {
                try await watch(meter)
                return false
            }
            while let whole = try await group.next() {
                if whole { group.cancelAll(); break }
            }
        }
        if meter.say(final: true) != nil { await beat(100) }
    }

    /// Beats, keep-alives and the stall, until cancelled.
    private func watch(_ meter: Meter) async throws {
        var kept = Date()
        while true {
            try await Task.sleep(for: .seconds(tick))
            if let n = meter.say(final: false) { await beat(n) }
            let quiet = meter.quiet
            if quiet > stall { throw Failure.stalled(minutes: Int(quiet / 60), percent: meter.percent) }
            if Date().timeIntervalSince(kept) >= every {
                kept = Date()
                guard await keepAlive() else { throw Failure.ended }
            }
        }
    }

    /// Up to `parallel` files at a time, videos first (the long ones; the photos fill in the gaps).
    private func files(job: String, names: [String], into folder: URL, meter: Meter, stream: DownloadStream) async throws {
        let video: (String) -> Int = { name in [".mov", ".mp4"].contains { name.lowercased().hasSuffix($0) } ? 0 : 1 }
        var waiting = names.sorted { (video($0), $0) < (video($1), $1) }.makeIterator()
        try await withThrowingTaskGroup(of: Void.self) { group in
            func next() {
                guard let name = waiting.next() else { return }
                group.addTask {
                    try await file("jobs/\(job)/files/\(name)", name: name, to: folder.appending(path: name), meter: meter, stream: stream)
                }
            }
            for _ in 0 ..< max(1, parallel) { next() }
            while try await group.next() != nil { next() }
        }
    }

    private func file(_ path: String, name: String, to local: URL, meter: Meter, stream: DownloadStream) async throws {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: local.path))?[.size] as? Int {
            meter.size(name, size)
            meter.hold(name, size)
            return
        }
        let part = local.appendingPathExtension("part")
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        var tries = 0
        while true {
            try Task.checkCancellation()
            if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
            let have = Int((try fm.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.intValue ?? 0)
            meter.hold(name, have)
            var r = request(path)
            if have > 0 { r.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }
            do {
                let http = try await stream.fetch(r, to: part, offset: have,
                                                  onSize: { size in meter.size(name, size) },
                                                  onBytes: { bytes in meter.add(name, bytes) },
                                                  onRestart: { meter.hold(name, 0) })
                let status = http.statusCode
                // "bytes 1200000-3145850/3145851", or "bytes */3145851" for a range past the end.
                let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) }
                switch status {
                case 206:
                    guard let total, http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(have)-") == true else {
                        throw URLError(.badServerResponse)
                    }
                    meter.size(name, total)
                case 200:
                    // The whole file (the relay did not take the range): from the start.
                    if http.expectedContentLength >= 0 { meter.size(name, Int(http.expectedContentLength)) }
                case 416 where total == have:
                    try fm.moveItem(at: part, to: local)
                    return
                case 416:
                    try? fm.removeItem(at: part)
                    fm.createFile(atPath: part.path, contents: nil)
                    meter.hold(name, 0)
                    continue
                case 429, 500...:
                    throw URLError(.cannotConnectToHost)
                default:
                    throw Failure.status(status, name)
                }
                let got = Int((try fm.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.intValue ?? 0)
                if let size = meter.sizeOf(name), got != size { throw URLError(.networkConnectionLost) }
                try fm.moveItem(at: part, to: local)
                return
            } catch let failure as Failure {
                throw failure
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                tries += 1
                try await Task.sleep(for: .seconds(delay(tries)))
            }
        }
    }

    private final class DownloadStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private final class Request {
            let continuation: CheckedContinuation<HTTPURLResponse, Error>
            let path: URL
            let offset: Int
            let onSize: @Sendable (Int) -> Void
            let onBytes: @Sendable (Int) -> Void
            let onRestart: @Sendable () -> Void
            var response: HTTPURLResponse?
            var file: FileHandle?
            var failure: Error?

            init(continuation: CheckedContinuation<HTTPURLResponse, Error>, path: URL, offset: Int,
                 onSize: @escaping @Sendable (Int) -> Void,
                 onBytes: @escaping @Sendable (Int) -> Void, onRestart: @escaping @Sendable () -> Void) {
                self.continuation = continuation
                self.path = path
                self.offset = offset
                self.onSize = onSize
                self.onBytes = onBytes
                self.onRestart = onRestart
            }
        }

        private let lock = NSLock()
        private var requests: [Int: Request] = [:]
        /// One session, made before any request: made lazily, the first four requests at once each made their own, their
        /// task numbers met in `requests`, and answers were lost for good.
        private var session: URLSession!

        init(configuration: URLSessionConfiguration) {
            super.init()
            session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        }

        func invalidate() { session.finishTasksAndInvalidate() }

        /// Ends when the request does, or at once when the task asking is cancelled (a stalled or taken-back fetch does
        /// not wait on a line that hangs).
        func fetch(_ request: URLRequest, to path: URL, offset: Int,
                   onSize: @escaping @Sendable (Int) -> Void,
                   onBytes: @escaping @Sendable (Int) -> Void,
                   onRestart: @escaping @Sendable () -> Void) async throws -> HTTPURLResponse {
            let task = session.dataTask(with: request)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let entry = Request(continuation: continuation, path: path, offset: offset,
                                        onSize: onSize, onBytes: onBytes, onRestart: onRestart)
                    lock.withLock { requests[task.taskIdentifier] = entry }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let entry = lock.withLock({ requests[dataTask.taskIdentifier] }) else {
                completionHandler(.cancel); return
            }
            guard let http = response as? HTTPURLResponse else {
                entry.failure = URLError(.badServerResponse)
                completionHandler(.cancel)
                return
            }
            entry.response = http
            guard http.statusCode == 200 || http.statusCode == 206 else {
                completionHandler(.allow)
                return
            }
            // The file's size from the start of the answer, so the share grows while it comes (not at its end).
            let total = http.statusCode == 206
                ? http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) }
                : http.expectedContentLength >= 0 ? Int(http.expectedContentLength) : nil
            if let total { entry.onSize(total) }
            do {
                if !FileManager.default.fileExists(atPath: entry.path.path) {
                    FileManager.default.createFile(atPath: entry.path.path, contents: nil)
                }
                let file = try FileHandle(forWritingTo: entry.path)
                if http.statusCode == 200 && entry.offset > 0 {
                    try file.truncate(atOffset: 0)
                    entry.onRestart()
                }
                try file.seekToEnd()
                entry.file = file
                completionHandler(.allow)
            } catch {
                entry.failure = error
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let entry = lock.withLock({ requests[dataTask.taskIdentifier] }) else { return }
            guard let file = entry.file else { return }
            do {
                try file.write(contentsOf: data)
                entry.onBytes(data.count)
            } catch {
                entry.failure = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let entry = lock.withLock({ requests.removeValue(forKey: task.taskIdentifier) }) else { return }
            try? entry.file?.close()
            if let failure = entry.failure ?? error {
                entry.continuation.resume(throwing: failure)
            } else if let response = entry.response {
                entry.continuation.resume(returning: response)
            } else {
                entry.continuation.resume(throwing: URLError(.badServerResponse))
            }
        }
    }

    /// The bytes held and the sizes learnt, by file; the share said so far.
    private final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private let count: Int
        private var sizes: [String: Int] = [:]
        private var held: [String: Int] = [:]
        private var last = Date()
        private var said = 0

        init(count: Int) { self.count = count }

        func size(_ name: String, _ n: Int) { lock.withLock { sizes[name] = n } }
        func sizeOf(_ name: String) -> Int? { lock.withLock { sizes[name] } }
        func hold(_ name: String, _ n: Int) { lock.withLock { held[name] = n } }
        func add(_ name: String, _ n: Int) {
            guard n > 0 else { return }
            lock.withLock { held[name, default: 0] += n; last = Date() }
        }
        var done: Int { lock.withLock { held.values.reduce(0, +) } }
        var quiet: TimeInterval { lock.withLock { Date().timeIntervalSince(last) } }
        var percent: Int { lock.withLock { estimate() } }

        /// The share to tell, when it grew: up to 99 while files are on their way (the sizes of files not begun are
        /// guessed from those begun), 100 only at the end.
        func say(final: Bool) -> Int? {
            lock.withLock {
                let n = final ? 100 : estimate()
                guard n > said else { return nil }
                said = n
                return n
            }
        }

        /// Held under `lock`.
        private func estimate() -> Int {
            guard !sizes.isEmpty else { return 0 }
            let known = sizes.values.reduce(0, +)
            let total = Double(known) + Double(max(0, count - sizes.count)) * Double(known) / Double(sizes.count)
            guard total > 0 else { return 0 }
            return min(99, Int(Double(held.values.reduce(0, +)) / total * 100))
        }
    }
}

final class JobFetchProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last = 0

    var percent: Int { lock.withLock { last } }

    func shouldReport(_ percent: Int) -> Bool {
        lock.withLock {
            guard percent == 100 || percent >= last + 5 else { return false }
            last = percent
            return true
        }
    }
}
