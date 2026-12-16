import Foundation
import UIKit

/// Persistent, OS-managed background upload engine built on `URLSessionConfiguration.background`.
///
/// Why this exists:
/// - Foreground `URLSession.default` transfers are suspended/killed by iOS ~30 s after the user leaves the app or locks the screen.
/// - Handing staged files (`uploadTask(with:fromFile:)`) to a background `URLSession` delegates network transfer to `nsurlsessiond`,
///   so multi-photo posts and large chunked videos keep uploading while OneFlow is in the background or even terminated.
/// - Uses adaptive in-flight concurrency (`AdaptiveUploadWindow`: 1 in-flight on slow/flaky links to prevent bandwidth starvation,
///   ramping up to 4 parts / 6 photos on fast links), server-side `/parts` reconciliation on retries, honest byte/stage progress
///   via `didSendBodyData` + stall watchdog, and automatic `/complete` + `POST jobs/<jobId>` finalization on completion.
///
/// Security:
/// - Never persists Bearer tokens to disk (`job.json` stores only `publisherId` + `relayURL`); tokens live in memory while the
///   process is running and are resolved from `PublisherKeychain` (or legacy `RelayConfig.bundled`) on cold background wakes.
/// - Blocks all HTTP redirects (`willPerformHTTPRedirection` -> nil) so tokens can never leave the configured relay host.
/// - Used strictly for `.server` routes (never LAN pinned self-signed certs, never iCloud).
final class BackgroundUploader: NSObject, @unchecked Sendable {
    static let defaultIdentifier = "org.example.oneflow.upload.v1"
    static let shared = BackgroundUploader(identifier: defaultIdentifier)

    // MARK: - Persistent Ledger Models

    struct FileEntry: Codable {
        var name: String
        var remotePath: String
        var localPath: String
        var contentType: String
        /// 1-based photo number for receipt/retry reporting (nil for cover/video/parts/live .mov).
        var photoNumber: Int?
        var isPart: Bool
        var partIndex: Int?
        var attempt: Int
        var state: State
        /// Exact byte length of this staged file/part (optional for backward compatibility with older ledgers).
        var byteSize: Int64? = nil
        /// Logical remote filename (e.g. "video.mp4", "01.jpg", "01.mov") that this part belongs to.
        var partFileKey: String? = nil
        /// Maximum retry attempts allowed for this entry (defaults to 8 for parts, 4 for whole files).
        var maxAttempts: Int? = nil

        enum State: String, Codable {
            case pending, uploading, done, failed
        }

        var resolvedBytes: Int64 {
            if let byteSize, byteSize > 0 { return byteSize }
            let sz = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? NSNumber)?.int64Value ?? 0
            return max(0, sz)
        }

        var resolvedMaxAttempts: Int {
            maxAttempts ?? (isPart ? 8 : 4)
        }
    }

    struct VideoCompleteSpec: Codable {
        var remotePath: String
        var totalParts: Int
        var totalBytes: Int
        var completed: Bool
    }

    struct JobLedger: Codable {
        var jobId: String
        var projectId: UUID?
        var postId: UUID?
        var platformKey: String?
        var relayURL: URL
        var publisherId: String?
        var expectedCount: Int
        var trackPhotoReceipt: Bool
        var scheduled: Bool
        var files: [String: FileEntry]
        var videoComplete: VideoCompleteSpec?
        /// Additional per-file `/complete` specs when chunking multiple files (e.g. `01.jpg`, `01.mov`).
        var fileCompletes: [VideoCompleteSpec]? = nil
        /// True when any file in this job is uploaded in resumable chunks.
        var isChunked: Bool? = nil
        /// Staged manifest to submit once every file/part completes.
        var manifestData: Data?
        var manifestArmed: Bool
        var submitted: Bool
        var failedMessage: String?

        var hasUncompletedParts: Bool {
            if let vc = videoComplete, !vc.completed { return true }
            return (fileCompletes ?? []).contains { !$0.completed }
        }
    }

    enum JobOutcome: Sendable {
        case submitted
        case uncertain
        case failed(Error)
    }

    struct Callbacks {
        var onFileDone: (@Sendable (Int, Int) -> Void)?
        var onRetry: (@Sendable (Int, Int) -> Void)?
        var onPartDone: (@Sendable (Int, Int) -> Void)?
        var onProgress: (@Sendable (UploadProgress) -> Void)?
        var onComplete: ((JobOutcome) -> Void)?
    }

    /// Ephemeral in-memory scheduling & byte-progress state for an active job.
    private struct JobRuntime {
        var window: AdaptiveUploadWindow
        var pendingKeys: [String] = []
        var inFlightKeys = Set<String>()
        var backingOffKeys = Set<String>()
        var taskStartTimes: [String: CFAbsoluteTime] = [:]
        var inFlightSent: [String: Int64] = [:]
        var resumedParts: Int = 0
        var resumedBytes: Int64 = 0
        var doneBytes: Int64 = 0
        var totalBytes: Int64 = 0
        var totalParts: Int = 0
        var doneParts: Int = 0
        var lastProgressAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        var lastEmitAt: CFAbsoluteTime = 0
        var speedWindowStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        var speedWindowBytes: Int64 = 0
        var activeStage: UploadProgress.Stage = .uploading

        init(chunked: Bool) {
            self.window = AdaptiveUploadWindow(initial: chunked ? 1 : 2, max: chunked ? 4 : 6)
        }

        func progressSnapshot(stage overrideStage: UploadProgress.Stage? = nil) -> UploadProgress {
            let live = inFlightSent.values.reduce(0, +)
            let sent = min(max(totalBytes, resumedBytes + doneBytes + live), resumedBytes + doneBytes + live)
            return UploadProgress(
                sentBytes: totalBytes > 0 ? min(totalBytes, sent) : sent,
                totalBytes: totalBytes,
                doneParts: doneParts,
                totalParts: totalParts,
                resumedParts: resumedParts,
                bytesPerSecond: window.ewmaBytesPerSec,
                stage: overrideStage ?? activeStage
            )
        }
    }

    // MARK: - State

    let identifier: String
    private let rootDir: URL
    private let lock = NSLock()
    private var session: URLSession!
    private var ledgers: [String: JobLedger] = [:]
    private var runtimes: [String: JobRuntime] = [:]
    /// Bearer tokens kept strictly in memory (never written to disk).
    private var liveTokens: [String: String] = [:]
    /// Active UI / test waiters attached to a job in the current process.
    private var callbacks: [String: Callbacks] = [:]
    /// Exact typed errors for jobs that failed before `waitForJob` attached (or while rendering).
    private var terminalErrors: [String: Error] = [:]
    /// Jobs taken back on the phone while uploading (`stop`): nothing more of them is staged, sent or submitted.
    private var stopped: Set<String> = []
    /// Accumulated HTTP response body per `taskIdentifier` (small JSON error bodies, capped at 4 KB).
    private var responseData: [Int: Data] = [:]
    /// Pending retry tasks keyed by "jobId|fileKey".
    private var retryTasks: [String: Task<Void, Never>] = [:]
    /// Per-job stall watchdog timers (active only while UI `onProgress` is attached).
    private var watchdogs: [String: DispatchSourceTimer] = [:]
    /// Jobs currently running finalization (`complete` / `POST jobs/<id>`).
    private var finalizing = Set<String>()
    /// Background wake completion handler delivered by `UIApplicationDelegate`.
    private var bgEventsCompletion: (() -> Void)?
    private var sessionFinishedEvents = false
    /// Active tasks in flight count for draining before calling `bgEventsCompletion`.
    private var pendingFinalizers = 0
    private let ioQueue = DispatchQueue(label: "pubflow.bgupload.io", qos: .utility)

    init(identifier: String, rootDir: URL? = nil) {
        self.identifier = identifier
        if let rootDir {
            self.rootDir = rootDir
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDir = base.appendingPathComponent("OneFlowBgUploads", isDirectory: true)
        }
        super.init()
        try? FileManager.default.createDirectory(at: self.rootDir, withIntermediateDirectories: true)

        let cfg = URLSessionConfiguration.background(withIdentifier: identifier)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.shouldUseExtendedBackgroundIdleMode = true
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.waitsForConnectivity = false
        cfg.allowsCellularAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        cfg.allowsExpensiveNetworkAccess = true
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 3600
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData

        let queue = OperationQueue()
        queue.name = "pubflow.bgupload.delegate"
        queue.maxConcurrentOperationCount = 1
        self.session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)

        loadLedgersFromDisk()
    }

    // MARK: - Inspection (for StatusSync & Tests)

    var sessionConfiguration: URLSessionConfiguration { session.configuration }

    /// True while a job is actively uploading or finalizing in the background.
    /// `StatusSync.refresh` checks this so reopening the app never prematurely marks a live background upload as failed.
    func isActive(_ jobId: String) -> Bool {
        lock.withLock {
            guard let l = ledgers[jobId] else { return false }
            return !l.submitted && l.failedMessage == nil
        }
    }

    func failure(for jobId: String) -> Error? {
        lock.withLock { terminalErrors[jobId] }
    }

    func setLiveToken(_ token: String, for jobId: String) {
        lock.withLock { liveTokens[jobId] = token }
    }

    func invalidate() {
        let timers: [DispatchSourceTimer] = lock.withLock {
            let all = Array(watchdogs.values)
            watchdogs.removeAll()
            for (_, t) in retryTasks { t.cancel() }
            retryTasks.removeAll()
            return all
        }
        timers.forEach { $0.cancel() }
        session.invalidateAndCancel()
    }

    func ledgerURL(for jobId: String) -> URL {
        jobDir(jobId).appendingPathComponent("job.json")
    }

    private func jobDir(_ jobId: String) -> URL {
        rootDir.appendingPathComponent(jobId, isDirectory: true)
    }

    private func filesDir(_ jobId: String) -> URL {
        jobDir(jobId).appendingPathComponent("files", isDirectory: true)
    }

    // MARK: - App Lifecycle Hooks

    /// Called from `CloudAppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == self.identifier else {
            completionHandler()
            return
        }
        lock.withLock {
            bgEventsCompletion = completionHandler
            sessionFinishedEvents = false
        }
        resumePendingIfNeeded()
    }

    /// Reconnects persisted ledgers with `nsurlsessiond` tasks on launch/background wake.
    func resumePendingIfNeeded() {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            var activeKeys = Set<String>()
            for t in tasks {
                if let desc = t.taskDescription, (t.state == .running || t.state == .suspended) {
                    activeKeys.insert(desc)
                }
            }
            var toPump: [String] = []
            var toFinalize: [String] = []
            var staleToRemove: [String] = []

            self.lock.lock()
            for (jid, var ledger) in self.ledgers {
                if ledger.submitted || ledger.failedMessage != nil {
                    staleToRemove.append(jid)
                    continue
                }
                if Self.allFilesUploaded(ledger) && (ledger.manifestArmed || (ledger.hasUncompletedParts && ledger.manifestData == nil)) {
                    toFinalize.append(jid)
                    continue
                }
                var rt = self.runtimes[jid] ?? self.rebuildRuntimeLocked(for: ledger)
                var changed = false
                let sortedKeys = Self.sortedFileKeys(ledger.files)
                for fk in sortedKeys {
                    guard var entry = ledger.files[fk], entry.state == .pending || entry.state == .uploading else { continue }
                    let key = Self.taskKey(jobId: jid, fileKey: fk)
                    if activeKeys.contains(key) {
                        rt.inFlightKeys.insert(fk)
                    } else if !rt.backingOffKeys.contains(fk), FileManager.default.fileExists(atPath: entry.localPath) {
                        if entry.state == .uploading {
                            entry.state = .pending
                            ledger.files[fk] = entry
                            changed = true
                        }
                        if !rt.pendingKeys.contains(fk) {
                            rt.pendingKeys.append(fk)
                        }
                    }
                }
                if changed { self.ledgers[jid] = ledger }
                self.runtimes[jid] = rt
                if !rt.pendingKeys.isEmpty {
                    toPump.append(jid)
                }
            }
            self.lock.unlock()

            for jid in staleToRemove { self.cleanupJob(jid) }
            for jid in toPump { self.pumpQueue(jobId: jid) }
            for jid in toFinalize { self.maybeFinalize(jobId: jid) }
        }
    }

    // MARK: - Job API

    /// Begins a persistent background upload job. Safe to call before all files are rendered so files can be
    /// enqueued one-by-one as soon as each photo finishes rendering.
    func beginJob(jobId: String,
                  relay: Relay,
                  expectedCount: Int,
                  trackPhotoReceipt: Bool = false,
                  projectId: UUID? = nil,
                  postId: UUID? = nil,
                  platformKey: String? = nil,
                  scheduled: Bool = false,
                  videoComplete: VideoCompleteSpec? = nil,
                  isChunked: Bool = false) throws {
        guard Relay.allowed(relay.cfg.url), relay.cfg.pin == nil, !RelayAddress.onLAN(relay.cfg.url) else {
            throw RelayError.unreachable
        }
        if isStopped(jobId) { throw CancellationError() }
        let dir = filesDir(jobId)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let chunkedFlag = isChunked || videoComplete != nil
        let ledger = JobLedger(
            jobId: jobId,
            projectId: projectId,
            postId: postId,
            platformKey: platformKey,
            relayURL: relay.cfg.url,
            publisherId: relay.cfg.publisher,
            expectedCount: expectedCount,
            trackPhotoReceipt: trackPhotoReceipt,
            scheduled: scheduled,
            files: [:],
            videoComplete: videoComplete,
            fileCompletes: nil,
            isChunked: chunkedFlag,
            manifestData: nil,
            manifestArmed: false,
            submitted: false,
            failedMessage: nil
        )
        lock.withLock {
            ledgers[jobId] = ledger
            runtimes[jobId] = JobRuntime(chunked: chunkedFlag)
            liveTokens[jobId] = relay.cfg.token
            terminalErrors.removeValue(forKey: jobId)
        }
        saveLedger(ledger)
    }

    /// Stages `sourceURL` inside the persistent job directory (hard-link first for zero copy, fallback to copy)
    /// and enqueues it onto the adaptive background upload scheduler.
    func enqueueFile(jobId: String,
                     fileKey: String? = nil,
                     remotePath: String,
                     sourceURL: URL,
                     contentType: String,
                     photoNumber: Int? = nil,
                     isPart: Bool = false,
                     partIndex: Int? = nil,
                     partFileKey: String? = nil,
                     maxAttempts: Int? = nil) throws {
        if isStopped(jobId) { throw CancellationError() }
        let key = fileKey ?? remotePath
        let safeFileName = key.replacingOccurrences(of: "/", with: "_")
        let dest = filesDir(jobId).appendingPathComponent(safeFileName)
        let fm = FileManager.default
        try fm.createDirectory(at: filesDir(jobId), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
        do {
            try fm.linkItem(at: sourceURL, to: dest)
        } catch {
            try fm.copyItem(at: sourceURL, to: dest)
        }
        let byteSize = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0

        let entry = FileEntry(
            name: safeFileName,
            remotePath: remotePath,
            localPath: dest.path,
            contentType: contentType,
            photoNumber: photoNumber,
            isPart: isPart,
            partIndex: partIndex,
            attempt: 0,
            state: .pending,
            byteSize: byteSize,
            partFileKey: partFileKey,
            maxAttempts: maxAttempts
        )

        var shouldPump = false
        var snapshot: JobLedger?
        lock.withLock {
            guard var ledger = ledgers[jobId], ledger.failedMessage == nil, !ledger.submitted else { return }
            let previousSize = ledger.files[key]?.resolvedBytes ?? 0
            ledger.files[key] = entry
            if isPart { ledger.isChunked = true }
            ledgers[jobId] = ledger
            var rt = runtimes[jobId] ?? rebuildRuntimeLocked(for: ledger)
            rt.totalBytes = max(0, rt.totalBytes - previousSize) + byteSize
            if !rt.pendingKeys.contains(key) && !rt.inFlightKeys.contains(key) {
                rt.pendingKeys.append(key)
            }
            runtimes[jobId] = rt
            snapshot = ledger
            shouldPump = true
        }
        if let snapshot { saveLedger(snapshot) }
        if shouldPump {
            pumpQueue(jobId: jobId)
        }
    }

    /// Slices and enqueues any large job file (`01.jpg`, `01.mov`, `cover.jpg`, `video.mp4`) into an already-started
    /// background job using resumable chunks, adjusting `expectedCount` and registering its `/complete` spec.
    @discardableResult
    func enqueueChunkedFile(jobId: String,
                            relay: Relay,
                            remoteName: String,
                            file: URL,
                            partBytes: Int,
                            photoNumber: Int? = nil,
                            preloadedParts: [Int: Int]? = nil) async throws -> (resumed: Int, totalParts: Int) {
        let total = Clip.size(file)
        let count = max(1, (total + partBytes - 1) / partBytes)
        let baseRel = "jobs/\(jobId)/files/\(remoteName)"

        let have: [Int: Int]
        if let preloadedParts {
            have = preloadedParts
        } else {
            have = await relay.uploadedParts(job: jobId, name: remoteName) ?? [:]
        }
        func partLen(_ i: Int) -> Int { min(partBytes, total - i * partBytes) }
        let missing = (0..<count).filter { have[$0] != partLen($0) }
        let resumedCount = count - missing.count
        let resumedBytes: Int64 = (0..<count).reduce(0) { acc, i in
            have[i] == partLen(i) ? acc + Int64(partLen(i)) : acc
        }

        let spec = VideoCompleteSpec(
            remotePath: "\(baseRel)/complete",
            totalParts: count,
            totalBytes: total,
            completed: false
        )

        var snapshot: JobLedger?
        var readyNow = false
        lock.withLock {
            guard var ledger = ledgers[jobId], !ledger.submitted, ledger.failedMessage == nil else { return }
            // Caller counted this logical file as 1 in beginJob(expectedCount:); adjust to actual missing part count.
            ledger.expectedCount = max(0, ledger.expectedCount + missing.count - 1)
            ledger.isChunked = true
            var list = ledger.fileCompletes ?? []
            list.append(spec)
            ledger.fileCompletes = list
            ledgers[jobId] = ledger
            var rt = runtimes[jobId] ?? JobRuntime(chunked: true)
            if rt.window.maxWindow > 4 {
                rt.window = AdaptiveUploadWindow(initial: 1, max: 4)
            }
            rt.resumedParts += resumedCount
            rt.resumedBytes += resumedBytes
            rt.totalBytes += resumedBytes
            rt.totalParts += count
            rt.doneParts += resumedCount
            runtimes[jobId] = rt
            snapshot = ledger
            readyNow = missing.isEmpty && Self.allFilesUploaded(ledger) && ledger.manifestArmed
        }
        if let snapshot { saveLedger(snapshot) }

        if !missing.isEmpty {
            let partsStageDir = jobDir(jobId).appendingPathComponent("staging-\(remoteName)-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: partsStageDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: partsStageDir) }
            let copyBufSize = 1024 * 1024
            for partIdx in missing {
                try Task.checkCancellation()
                let length = partLen(partIdx)
                let partFile = partsStageDir.appendingPathComponent("part-\(partIdx).bin")
                try await Self.slicePart(from: file, offset: UInt64(partIdx * partBytes), length: length, to: partFile, bufSize: copyBufSize)
                try enqueueFile(
                    jobId: jobId,
                    fileKey: "\(remoteName)#part-\(partIdx)",
                    remotePath: "\(baseRel)/parts/\(partIdx)",
                    sourceURL: partFile,
                    contentType: "application/octet-stream",
                    photoNumber: photoNumber,
                    isPart: true,
                    partIndex: partIdx,
                    partFileKey: remoteName,
                    maxAttempts: 8
                )
                try? FileManager.default.removeItem(at: partFile)
            }
        } else if readyNow {
            maybeFinalize(jobId: jobId)
        }
        return (resumedCount, count)
    }

    /// Arms the job's final manifest so that once every file finishes uploading (even if OneFlow is woken
    /// in the background after suspension/termination), `BackgroundUploader` automatically submits `POST jobs/<jobId>`.
    func armSubmit(jobId: String, manifestData: Data, expectedCount: Int? = nil) {
        var snapshot: JobLedger?
        var readyNow = false
        lock.withLock {
            guard var ledger = ledgers[jobId], !ledger.submitted, ledger.failedMessage == nil else { return }
            if let expectedCount { ledger.expectedCount = expectedCount }
            ledger.manifestData = manifestData
            ledger.manifestArmed = true
            ledgers[jobId] = ledger
            snapshot = ledger
            readyNow = Self.allFilesUploaded(ledger)
        }
        if let snapshot { saveLedger(snapshot) }
        if readyNow {
            maybeFinalize(jobId: jobId)
        }
    }

    /// Waits for all files to upload (and, if armed, for manifest submission to finish) while streaming live
    /// byte/part progress, stall notifications, and retry callbacks back to the caller.
    func waitForJob(_ jobId: String,
                    onFileDone: (@Sendable (Int, Int) -> Void)? = nil,
                    onPartDone: (@Sendable (Int, Int) -> Void)? = nil,
                    onRetry: (@Sendable (Int, Int) -> Void)? = nil,
                    onProgress: (@Sendable (UploadProgress) -> Void)? = nil) async throws {
        let outcome: JobOutcome = await withCheckedContinuation { cont in
            var immediate: JobOutcome?
            var doneSoFar = 0
            var totalExpected = 0
            var initialProgress: UploadProgress?
            var readyToFinalize = false
            var shouldStartWatchdog = false

            lock.lock()
            if stopped.contains(jobId) {
                immediate = .failed(CancellationError())
            } else if let err = terminalErrors.removeValue(forKey: jobId) {
                immediate = .failed(err)
            } else if let ledger = ledgers[jobId] {
                if ledger.submitted {
                    immediate = .submitted
                } else if let msg = ledger.failedMessage {
                    immediate = .failed(RelayError.http(500, msg))
                } else {
                    doneSoFar = ledger.files.values.filter { $0.state == .done }.count
                    totalExpected = max(ledger.expectedCount, ledger.files.count)
                    callbacks[jobId] = Callbacks(
                        onFileDone: onFileDone,
                        onRetry: onRetry,
                        onPartDone: onPartDone,
                        onProgress: onProgress,
                        onComplete: { result in cont.resume(returning: result) }
                    )
                    if let rt = runtimes[jobId] {
                        initialProgress = rt.progressSnapshot()
                    }
                    if onProgress != nil { shouldStartWatchdog = true }
                    if Self.allFilesUploaded(ledger) && (ledger.manifestArmed || (ledger.hasUncompletedParts && ledger.manifestData == nil)) {
                        readyToFinalize = true
                    }
                }
            } else {
                immediate = .failed(RelayError.unreachable)
            }
            lock.unlock()

            if let immediate {
                cont.resume(returning: immediate)
                return
            }
            if shouldStartWatchdog {
                startWatchdog(for: jobId)
            }
            if doneSoFar > 0 {
                onFileDone?(doneSoFar, totalExpected)
            }
            if let initialProgress {
                onProgress?(initialProgress)
            }
            if readyToFinalize {
                maybeFinalize(jobId: jobId)
            }
        }

        switch outcome {
        case .submitted:
            return
        case .uncertain:
            throw RelayError.uncertain
        case .failed(let error):
            throw error
        }
    }

    func stop(_ jobId: String) {
        _ = lock.withLock { stopped.insert(jobId) }
        cancelJob(jobId)
        UploadResumeStore.shared.clear(jobId: jobId)
    }

    func isStopped(_ jobId: String) -> Bool {
        lock.withLock { stopped.contains(jobId) }
    }

    /// Cancels an active job (for example, if rendering a later photo failed before submission) and cleans up staged files.
    func cancelJob(_ jobId: String) {
        let prefix = jobId + "|"
        var toCancelRetries: [Task<Void, Never>] = []
        var timer: DispatchSourceTimer?
        var cb: Callbacks?
        lock.withLock {
            ledgers[jobId]?.failedMessage = "cancelled"
            cb = callbacks.removeValue(forKey: jobId)
            timer = watchdogs.removeValue(forKey: jobId)
            for (k, task) in retryTasks where k.hasPrefix(prefix) {
                toCancelRetries.append(task)
                retryTasks.removeValue(forKey: k)
            }
        }
        timer?.cancel()
        toCancelRetries.forEach { $0.cancel() }
        session.getAllTasks { tasks in
            for t in tasks where t.taskDescription?.hasPrefix(prefix) == true {
                t.cancel()
            }
        }
        cleanupJob(jobId)
        cb?.onComplete?(.failed(CancellationError()))
    }

    /// Streams a video or large file into disconnect-resilient staged part files using a 1 MB copy buffer
    /// (low peak RAM) and uploads only missing parts through the adaptive background scheduler.
    func uploadVideoParts(jobId: String,
                          relay: Relay,
                          file: URL,
                          partBytes: Int,
                          remoteName: String = "video.mp4",
                          coverURL: URL? = nil,
                          projectId: UUID? = nil,
                          postId: UUID? = nil,
                          platformKey: String? = nil,
                          scheduled: Bool = false,
                          manifestData: Data? = nil,
                          preloadedParts: [Int: Int]? = nil,
                          onProgress: (@Sendable (UploadProgress) -> Void)? = nil,
                          onPartDone: (@Sendable (Int, Int) -> Void)? = nil) async throws {
        let total = Clip.size(file)
        let count = max(1, (total + partBytes - 1) / partBytes)
        let baseRel = "jobs/\(jobId)/files/\(remoteName)"

        let have: [Int: Int]
        if let preloadedParts {
            have = preloadedParts
        } else {
            have = await relay.uploadedParts(job: jobId, name: remoteName) ?? [:]
        }
        func partLen(_ i: Int) -> Int { min(partBytes, total - i * partBytes) }
        let missing = (0..<count).filter { have[$0] != partLen($0) }
        let ready = count - missing.count
        let resumedBytes: Int64 = (0..<count).reduce(0) { acc, i in
            have[i] == partLen(i) ? acc + Int64(partLen(i)) : acc
        }
        let coverBytes: Int64 = coverURL.map { Int64(Clip.size($0)) } ?? 0
        let grandTotalBytes = Int64(total) + coverBytes

        onPartDone?(ready, count)
        onProgress?(UploadProgress(
            sentBytes: resumedBytes, totalBytes: grandTotalBytes,
            doneParts: ready, totalParts: count, resumedParts: ready,
            bytesPerSecond: 0, stage: .uploading
        ))

        let completeSpec = VideoCompleteSpec(
            remotePath: baseRel + "/complete",
            totalParts: count,
            totalBytes: total,
            completed: false
        )
        let expectedFiles = missing.count + (coverURL != nil ? 1 : 0)
        try beginJob(
            jobId: jobId,
            relay: relay,
            expectedCount: expectedFiles,
            trackPhotoReceipt: false,
            projectId: projectId,
            postId: postId,
            platformKey: platformKey,
            scheduled: scheduled,
            videoComplete: completeSpec,
            isChunked: true
        )

        lock.withLock {
            var rt = runtimes[jobId] ?? JobRuntime(chunked: true)
            rt.resumedParts = ready
            rt.resumedBytes = resumedBytes
            rt.totalBytes = resumedBytes
            rt.totalParts = count
            rt.doneParts = ready
            runtimes[jobId] = rt
        }

        // Slice missing parts to disk with a bounded 1 MB streaming buffer (never holding whole video in RAM).
        // As soon as part 0 is sliced (~1 ms), pumpQueue starts uploading immediately while later parts slice.
        if !missing.isEmpty {
            let partsStageDir = jobDir(jobId).appendingPathComponent("staging-parts", isDirectory: true)
            try FileManager.default.createDirectory(at: partsStageDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: partsStageDir) }

            let copyBufSize = 1024 * 1024
            for partIdx in missing {
                try Task.checkCancellation()
                let length = partLen(partIdx)
                let partFile = partsStageDir.appendingPathComponent("part-\(partIdx).bin")
                try await Self.slicePart(from: file, offset: UInt64(partIdx * partBytes), length: length, to: partFile, bufSize: copyBufSize)
                try enqueueFile(
                    jobId: jobId,
                    fileKey: "part-\(partIdx)",
                    remotePath: "\(baseRel)/parts/\(partIdx)",
                    sourceURL: partFile,
                    contentType: "application/octet-stream",
                    photoNumber: nil,
                    isPart: true,
                    partIndex: partIdx,
                    partFileKey: remoteName,
                    maxAttempts: 8
                )
                try? FileManager.default.removeItem(at: partFile)
            }
        }

        if let coverURL {
            try enqueueFile(
                jobId: jobId,
                fileKey: "cover.jpg",
                remotePath: "jobs/\(jobId)/files/cover.jpg",
                sourceURL: coverURL,
                contentType: "image/jpeg",
                photoNumber: nil,
                isPart: false,
                partIndex: nil,
                maxAttempts: 4
            )
        }

        if let manifestData {
            armSubmit(jobId: jobId, manifestData: manifestData, expectedCount: expectedFiles)
        }

        try await waitForJob(
            jobId,
            onPartDone: { doneParts, _ in
                onPartDone?(ready + doneParts, count)
            },
            onProgress: onProgress
        )
    }

    private static func slicePart(from file: URL, offset: UInt64, length: Int, to partFile: URL, bufSize: Int) async throws {
        try await Task.detached(priority: .userInitiated) {
            let reader = try FileHandle(forReadingFrom: file)
            defer { try? reader.close() }
            try reader.seek(toOffset: offset)
            FileManager.default.createFile(atPath: partFile.path, contents: nil)
            let writer = try FileHandle(forWritingTo: partFile)
            defer { try? writer.close() }
            var remaining = length
            while remaining > 0 {
                let chunk = try reader.read(upToCount: min(bufSize, remaining)) ?? Data()
                if chunk.isEmpty { throw RelayError.unreachable }
                try writer.write(contentsOf: chunk)
                remaining -= chunk.count
            }
        }.value
    }

    // MARK: - Internal Adaptive Scheduling & Finalization

    private static func taskKey(jobId: String, fileKey: String) -> String { "\(jobId)|\(fileKey)" }

    private static func parseTaskKey(_ desc: String?) -> (jobId: String, fileKey: String)? {
        guard let desc, let sep = desc.firstIndex(of: "|") else { return nil }
        let jid = String(desc[..<sep])
        let fk = String(desc[desc.index(after: sep)...])
        return jid.isEmpty || fk.isEmpty ? nil : (jid, fk)
    }

    private static func allFilesUploaded(_ ledger: JobLedger) -> Bool {
        if ledger.expectedCount == 0 { return true }
        guard ledger.files.count >= ledger.expectedCount else { return false }
        return ledger.files.values.allSatisfy { $0.state == .done }
    }

    private static func sortedFileKeys(_ files: [String: FileEntry]) -> [String] {
        files.keys.sorted { a, b in
            let ea = files[a]
            let eb = files[b]
            if let pa = ea?.partIndex, let pb = eb?.partIndex, ea?.partFileKey == eb?.partFileKey {
                return pa < pb
            }
            return a < b
        }
    }

    private func rebuildRuntimeLocked(for ledger: JobLedger) -> JobRuntime {
        let chunked = ledger.isChunked == true || ledger.videoComplete != nil || !(ledger.fileCompletes ?? []).isEmpty
            || ledger.files.values.contains { $0.isPart }
        var rt = JobRuntime(chunked: chunked)
        var doneB: Int64 = 0
        var totalB: Int64 = 0
        var doneP = 0
        for e in ledger.files.values {
            let sz = e.resolvedBytes
            totalB += sz
            if e.state == .done {
                doneB += sz
                if e.isPart { doneP += 1 }
            }
        }
        rt.doneBytes = doneB
        rt.totalBytes = totalB
        rt.doneParts = doneP
        rt.totalParts = ledger.videoComplete?.totalParts
            ?? (ledger.fileCompletes ?? []).reduce(0) { $0 + $1.totalParts }
        return rt
    }

    private func resolveToken(for ledger: JobLedger) -> String? {
        if let live = lock.withLock({ liveTokens[ledger.jobId] }) { return live }
        if let pub = ledger.publisherId {
            let tok: String? = Thread.isMainThread
                ? MainActor.assumeIsolated { PublisherKeychain.token(pub) }
                : DispatchQueue.main.sync { PublisherKeychain.token(pub) }
            if let tok {
                lock.withLock { liveTokens[ledger.jobId] = tok }
                return tok
            }
        }
        if let legacy = RelayConfig.bundled?.token {
            lock.withLock { liveTokens[ledger.jobId] = legacy }
            return legacy
        }
        return nil
    }

    /// Dispatches pending files up to `runtime.window.window` without holding `lock` during URLSession calls.
    private func pumpQueue(jobId: String) {
        var toLaunch: [(ledger: JobLedger, fileKey: String, entry: FileEntry)] = []
        var ledgerSnapshot: JobLedger?

        lock.withLock {
            guard var ledger = ledgers[jobId], ledger.failedMessage == nil, !ledger.submitted else { return }
            var rt = runtimes[jobId] ?? rebuildRuntimeLocked(for: ledger)
            let now = CFAbsoluteTimeGetCurrent()

            while rt.inFlightKeys.count < rt.window.window, !rt.pendingKeys.isEmpty {
                let fk = rt.pendingKeys.removeFirst()
                guard var entry = ledger.files[fk],
                      entry.state == .pending,
                      !rt.inFlightKeys.contains(fk),
                      !rt.backingOffKeys.contains(fk) else { continue }
                entry.state = .uploading
                ledger.files[fk] = entry
                rt.inFlightKeys.insert(fk)
                rt.taskStartTimes[fk] = now
                if rt.inFlightKeys.count == 1 { rt.lastProgressAt = now }
                toLaunch.append((ledger, fk, entry))
            }

            if !toLaunch.isEmpty {
                ledgers[jobId] = ledger
                runtimes[jobId] = rt
                ledgerSnapshot = ledger
            } else {
                runtimes[jobId] = rt
            }
        }

        guard !toLaunch.isEmpty else { return }
        if let ledgerSnapshot { saveLedger(ledgerSnapshot) }

        for item in toLaunch {
            launchUploadTask(ledger: item.ledger, fileKey: item.fileKey, entry: item.entry, delay: 0)
        }
    }

    private func launchUploadTask(ledger: JobLedger, fileKey: String, entry: FileEntry, delay: TimeInterval) {
        let jobId = ledger.jobId
        guard let token = resolveToken(for: ledger) else {
            failJob(jobId, error: RelayError.revoked)
            return
        }
        let localURL = URL(fileURLWithPath: entry.localPath)
        guard FileManager.default.fileExists(atPath: localURL.path) else {
            failJob(jobId, error: RelayError.unreachable)
            return
        }
        let remoteURL = ledger.relayURL.appendingPathComponent(entry.remotePath)
        guard Relay.allowed(remoteURL), !RelayAddress.onLAN(remoteURL) else {
            failJob(jobId, error: RelayError.unreachable)
            return
        }

        var req = URLRequest(url: remoteURL, timeoutInterval: entry.isPart ? 45 : 60)
        req.httpMethod = "PUT"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(entry.contentType, forHTTPHeaderField: "Content-Type")

        let task = session.uploadTask(with: req, fromFile: localURL)
        task.taskDescription = Self.taskKey(jobId: jobId, fileKey: fileKey)
        if delay > 0 {
            task.earliestBeginDate = Date().addingTimeInterval(delay)
        }
        task.resume()
    }

    private func startWatchdog(for jobId: String) {
        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            self?.checkStall(jobId: jobId)
        }
        var oldTimer: DispatchSourceTimer?
        lock.withLock {
            oldTimer = watchdogs[jobId]
            watchdogs[jobId] = timer
        }
        oldTimer?.cancel()
        timer.resume()
    }

    private func checkStall(jobId: String) {
        var emit: ((UploadProgress) -> Void, UploadProgress)?
        lock.withLock {
            guard let ledger = ledgers[jobId], !ledger.submitted, ledger.failedMessage == nil,
                  !finalizing.contains(jobId),
                  var rt = runtimes[jobId],
                  !rt.inFlightKeys.isEmpty,
                  rt.backingOffKeys.isEmpty,
                  let onProgress = callbacks[jobId]?.onProgress else { return }
            let quiet = CFAbsoluteTimeGetCurrent() - rt.lastProgressAt
            // Scale stall threshold with active chunk size / observed speed (floor 25s, cap 40s)
            // so healthy 50 KB/s 1 MB chunks (~20.5s wire drain after socket-buffer write) never false-alarm.
            let activeMaxBytes = rt.inFlightKeys.compactMap { ledger.files[$0]?.resolvedBytes }.max() ?? 0
            let expectedSec: Double
            if rt.window.ewmaBytesPerSec > 0 && activeMaxBytes > 0 {
                expectedSec = Double(activeMaxBytes) / rt.window.ewmaBytesPerSec
            } else {
                expectedSec = 15.0
            }
            let threshold = min(40.0, max(25.0, expectedSec * 1.6))
            guard quiet >= threshold else { return }
            let activePart = rt.inFlightKeys
                .compactMap { ledger.files[$0]?.partIndex }
                .min()
                .map { $0 + 1 }
            let totalP = rt.totalParts > 0 ? rt.totalParts : nil
            rt.activeStage = .stalled(part: activePart, totalParts: totalP, quietSeconds: Int(quiet.rounded(.down)))
            runtimes[jobId] = rt
            emit = (onProgress, rt.progressSnapshot())
        }
        if let (cb, snap) = emit { cb(snap) }
    }

    private func maybeFinalize(jobId: String) {
        var ledgerToFinish: JobLedger?
        lock.withLock {
            guard let ledger = ledgers[jobId],
                  !ledger.submitted,
                  ledger.failedMessage == nil,
                  Self.allFilesUploaded(ledger),
                  !finalizing.contains(jobId) else { return }
            guard ledger.manifestArmed || (ledger.hasUncompletedParts && ledger.manifestData == nil && callbacks[jobId] != nil) else {
                return
            }
            finalizing.insert(jobId)
            pendingFinalizers += 1
            ledgerToFinish = ledger
        }
        guard let ledger = ledgerToFinish else { return }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var bgTask = UIBackgroundTaskIdentifier.invalid
            bgTask = await MainActor.run {
                UIApplication.shared.beginBackgroundTask(withName: "pubflow-bg-submit") {
                    UIApplication.shared.endBackgroundTask(bgTask)
                }
            }
            defer {
                Task { @MainActor in
                    if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
                }
                self.lock.withLock {
                    self.finalizing.remove(jobId)
                    self.pendingFinalizers = max(0, self.pendingFinalizers - 1)
                }
                self.flushBackgroundCompletionIfReady()
            }

            guard let token = self.resolveToken(for: ledger) else {
                self.failJob(jobId, error: RelayError.revoked)
                return
            }

            // Step 1: Assemble any chunked files via POST .../complete
            var specs: [(isPrimary: Bool, index: Int, spec: VideoCompleteSpec)] = []
            if let vc = ledger.videoComplete, !vc.completed {
                specs.append((true, 0, vc))
            }
            if let extras = ledger.fileCompletes {
                for (idx, sp) in extras.enumerated() where !sp.completed {
                    specs.append((false, idx, sp))
                }
            }

            for item in specs {
                let assembleEmit: ((UploadProgress) -> Void, UploadProgress)? = self.lock.withLock {
                    guard let onProgress = self.callbacks[jobId]?.onProgress,
                          var rt = self.runtimes[jobId] else { return nil }
                    rt.activeStage = .assembling(totalParts: item.spec.totalParts)
                    self.runtimes[jobId] = rt
                    return (onProgress, rt.progressSnapshot())
                }
                if let (cb, snap) = assembleEmit { cb(snap) }

                do {
                    let body = try JSONSerialization.data(withJSONObject: [
                        "parts": item.spec.totalParts,
                        "bytes": item.spec.totalBytes
                    ])
                    let completeURL = ledger.relayURL.appendingPathComponent(item.spec.remotePath)
                    var attempt = 0
                    while true {
                        do {
                            _ = try await Relay.send(completeURL, method: "POST", body: body, type: "application/json",
                                                     token: token, timeout: 300, pin: nil)
                            break
                        } catch RelayError.unreachable where attempt < 4 {
                            attempt += 1
                            try await Task.sleep(for: .seconds(Relay.retryDelay(for: attempt)))
                        }
                    }
                    let updated: JobLedger? = self.lock.withLock {
                        if item.isPrimary {
                            self.ledgers[jobId]?.videoComplete?.completed = true
                        } else if var arr = self.ledgers[jobId]?.fileCompletes, item.index < arr.count {
                            arr[item.index].completed = true
                            self.ledgers[jobId]?.fileCompletes = arr
                        }
                        return self.ledgers[jobId]
                    }
                    if let updated { self.saveLedger(updated) }
                } catch {
                    self.failJob(jobId, error: error)
                    return
                }
            }

            // Step 2: If no manifest was armed (upload-only caller, e.g. standalone Relay.uploadParts), we're done!
            guard let manifestData = ledger.manifestData else {
                self.completeJobSuccess(jobId: jobId, ledger: ledger, didSubmitManifest: false)
                return
            }

            // Step 3: Clear PhotoUploadReceipt right before manifest POST (matching PublishSheet invariant)
            if ledger.trackPhotoReceipt {
                do { try PhotoUploadReceipt.clear(jobId) }
                catch {
                    self.failJob(jobId, error: error)
                    return
                }
            }

            // Step 4: Submit POST jobs/<jobId> with exact Relay.submit retry / 409 / uncertain semantics
            let submitURL = ledger.relayURL.appendingPathComponent("jobs/\(jobId)")
            let relay = Relay(cfg: RelayConfig(url: ledger.relayURL, token: token, publisher: ledger.publisherId))
            var attempt = 0
            while true {
                do {
                    _ = try await Relay.send(submitURL, method: "POST", body: manifestData, type: "application/json",
                                             token: token, timeout: 40, pin: nil)
                    self.completeJobSuccess(jobId: jobId, ledger: ledger, didSubmitManifest: true)
                    return
                } catch RelayError.unreachable {
                    guard attempt < 2 else {
                        self.completeJobUncertain(jobId: jobId, ledger: ledger)
                        return
                    }
                    attempt += 1
                    do { try await Task.sleep(for: .seconds(attempt == 1 ? 2 : 6)) }
                    catch {
                        self.completeJobUncertain(jobId: jobId, ledger: ledger)
                        return
                    }
                } catch RelayError.http(409, let why) where attempt > 0 {
                    guard let st = try? await relay.job(jobId) else {
                        self.completeJobUncertain(jobId: jobId, ledger: ledger)
                        return
                    }
                    if st.state != "uploading", st.state != "cancelled" {
                        self.completeJobSuccess(jobId: jobId, ledger: ledger, didSubmitManifest: true)
                        return
                    }
                    self.failJob(jobId, error: RelayError.http(409, why))
                    return
                } catch let e as RelayError where attempt == 0 && e.nothingTaken {
                    self.failJob(jobId, error: e)
                    return
                } catch {
                    self.completeJobUncertain(jobId: jobId, ledger: ledger)
                    return
                }
            }
        }
    }

    private func completeJobSuccess(jobId: String, ledger: JobLedger, didSubmitManifest: Bool) {
        if didSubmitManifest {
            UploadResumeStore.shared.clear(jobId: jobId)
        }
        let cb: Callbacks? = lock.withLock {
            ledgers[jobId]?.submitted = true
            return callbacks.removeValue(forKey: jobId)
        }
        cleanupJob(jobId)
        if let cb, let done = cb.onComplete {
            done(.submitted)
        } else if didSubmitManifest {
            updateStoreDetached(ledger: ledger, state: ledger.scheduled ? .scheduled : .queued, message: nil)
        }
    }

    private func completeJobUncertain(jobId: String, ledger: JobLedger) {
        // Never reuse a jobId whose POST jobs/<id> outcome is uncertain (avoids duplicate publish).
        UploadResumeStore.shared.clear(jobId: jobId)
        let cb: Callbacks? = lock.withLock {
            ledgers[jobId]?.submitted = true
            return callbacks.removeValue(forKey: jobId)
        }
        cleanupJob(jobId)
        if let cb, let done = cb.onComplete {
            done(.uncertain)
        } else {
            updateStoreDetached(ledger: ledger, state: .uploading, message: RelayError.uncertain.localizedDescription)
        }
    }

    private func failJob(_ jobId: String, error: Error) {
        let prefix = jobId + "|"
        var toCancelRetries: [Task<Void, Never>] = []
        var ledgerCopy: JobLedger?
        let cb: Callbacks? = lock.withLock {
            guard var l = ledgers[jobId], l.failedMessage == nil, !l.submitted else { return nil }
            l.failedMessage = error.localizedDescription
            ledgers[jobId] = l
            ledgerCopy = l
            for (k, task) in retryTasks where k.hasPrefix(prefix) {
                toCancelRetries.append(task)
                retryTasks.removeValue(forKey: k)
            }
            let waiting = callbacks.removeValue(forKey: jobId)
            if waiting == nil { terminalErrors[jobId] = error }
            return waiting
        }
        toCancelRetries.forEach { $0.cancel() }
        session.getAllTasks { tasks in
            for t in tasks where t.taskDescription?.hasPrefix(prefix) == true {
                t.cancel()
            }
        }
        cleanupJob(jobId)
        if let cb, let done = cb.onComplete {
            done(.failed(error))
        } else if let ledgerCopy {
            let msg = RouteFailure.say(error, way: .server, name: "")
            updateStoreDetached(ledger: ledgerCopy, state: .failed, message: msg)
        }
    }

    private func updateStoreDetached(ledger: JobLedger, state: PubState, message: String?) {
        guard let pid = ledger.projectId, let postId = ledger.postId, let key = ledger.platformKey else { return }
        Task { @MainActor in
            guard let store = AppObjects.store,
                  let post = store.project(pid)?.post(postId),
                  var rec = post.records.first(where: { $0.id == ledger.jobId }) else { return }
            rec.platforms[key] = PubPlatform(state: state, message: message)
            store.setRecord(rec, post: postId, pid: pid)
            store.flush()
        }
    }

    private func cleanupJob(_ jobId: String) {
        var timer: DispatchSourceTimer?
        lock.withLock {
            ledgers.removeValue(forKey: jobId)
            runtimes.removeValue(forKey: jobId)
            liveTokens.removeValue(forKey: jobId)
            timer = watchdogs.removeValue(forKey: jobId)
        }
        timer?.cancel()
        let dir = jobDir(jobId)
        ioQueue.async {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func flushBackgroundCompletionIfReady() {
        let completion: (() -> Void)? = lock.withLock {
            guard sessionFinishedEvents, pendingFinalizers == 0, let cb = bgEventsCompletion else { return nil }
            bgEventsCompletion = nil
            sessionFinishedEvents = false
            return cb
        }
        if let completion {
            DispatchQueue.main.async { completion() }
        }
    }

    // MARK: - Persistence

    private func loadLedgersFromDisk() {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil) else { return }
        let decoder = JSONDecoder()
        for dir in entries {
            let file = dir.appendingPathComponent("job.json")
            guard let data = try? Data(contentsOf: file),
                  let ledger = try? decoder.decode(JobLedger.self, from: data) else { continue }
            if ledger.submitted || ledger.failedMessage != nil {
                try? FileManager.default.removeItem(at: dir)
            } else {
                ledgers[ledger.jobId] = ledger
            }
        }
    }

    private func saveLedger(_ ledger: JobLedger) {
        let dir = jobDir(ledger.jobId)
        let url = ledgerURL(for: ledger.jobId)
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        ioQueue.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - URLSession Delegates

extension BackgroundUploader: URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Security: never carry Authorization token to a redirected host.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let parsed = Self.parseTaskKey(task.taskDescription) else { return }
        let jobId = parsed.jobId
        let fileKey = parsed.fileKey
        let now = CFAbsoluteTimeGetCurrent()

        var emit: ((UploadProgress) -> Void, UploadProgress)?
        lock.withLock {
            guard let ledger = ledgers[jobId], !ledger.submitted, ledger.failedMessage == nil,
                  let entry = ledger.files[fileKey],
                  var rt = runtimes[jobId] else { return }
            let cap = entry.resolvedBytes > 0 ? entry.resolvedBytes : max(totalBytesExpectedToSend, totalBytesSent)
            // Cap unconfirmed in-flight progress at 95% of the chunk until HTTP 200 confirms receipt on the relay.
            let unconfirmedCap = cap > 1 ? max(1, Int64(Double(cap) * 0.95)) : cap
            let clampedSent = min(unconfirmedCap, max(0, totalBytesSent))
            let prevSent = rt.inFlightSent[fileKey] ?? 0
            rt.inFlightSent[fileKey] = clampedSent
            rt.lastProgressAt = now

            // Detect nsurlsessiond silently restarting a PUT after a mid-transfer TCP RST / BrokenPipe:
            // totalBytesSent resets backward. Collapse adaptive window to 1 and report the retry honestly.
            if prevSent > 0 && clampedSent < prevSent {
                rt.window.recordFailure()
                let partNum = entry.partIndex.map { $0 + 1 }
                let totalP = rt.totalParts > 0 ? rt.totalParts : nil
                rt.activeStage = .retrying(
                    part: partNum, totalParts: totalP,
                    attempt: min(entry.resolvedMaxAttempts, max(1, entry.attempt + 1)),
                    maxAttempts: entry.resolvedMaxAttempts, waitSeconds: 0
                )
                rt.lastEmitAt = now
                if let cb = callbacks[jobId]?.onProgress {
                    emit = (cb, rt.progressSnapshot())
                }
                runtimes[jobId] = rt
                return
            }

            rt.speedWindowBytes += max(0, bytesSent)
            let sdt = now - rt.speedWindowStart
            if sdt >= 1.0 {
                rt.window.observeSpeed(Double(rt.speedWindowBytes) / sdt)
                rt.speedWindowBytes = 0
                rt.speedWindowStart = now
            }
            let wasInterrupted: Bool
            switch rt.activeStage {
            case .stalled:
                wasInterrupted = true
            case .retrying(_, _, _, _, let waitS) where waitS == 0 && clampedSent > prevSent:
                wasInterrupted = true
            default:
                wasInterrupted = false
            }
            if wasInterrupted && rt.backingOffKeys.isEmpty {
                rt.activeStage = .uploading
            }
            let shouldEmit = wasInterrupted || (now - rt.lastEmitAt >= 0.25) || (clampedSent >= unconfirmedCap)
            if shouldEmit {
                rt.lastEmitAt = now
                if let cb = callbacks[jobId]?.onProgress {
                    emit = (cb, rt.progressSnapshot())
                }
            }
            runtimes[jobId] = rt
        }
        if let (cb, snap) = emit { cb(snap) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            var buf = responseData[dataTask.taskIdentifier] ?? Data()
            if buf.count < 4096 {
                buf.append(data.prefix(4096 - buf.count))
                responseData[dataTask.taskIdentifier] = buf
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let body = lock.withLock { responseData.removeValue(forKey: task.taskIdentifier) } ?? Data()
        guard let parsed = Self.parseTaskKey(task.taskDescription) else { return }
        let jobId = parsed.jobId
        let fileKey = parsed.fileKey

        // Determine RelayError if any.
        let taskError: Error?
        if let error {
            if let u = error as? URLError, u.code == .cancelled {
                let stillLive = lock.withLock { ledgers[jobId]?.failedMessage == nil && ledgers[jobId]?.submitted == false }
                if !stillLive { return }
                taskError = RelayError.unreachable
            } else {
                taskError = Relay.wrap(error)
            }
        } else if let resp = task.response {
            do {
                try Relay.check(resp, body)
                taskError = nil
            } catch {
                taskError = error
            }
        } else {
            taskError = RelayError.unreachable
        }

        if let taskError {
            handleFileFailure(jobId: jobId, fileKey: fileKey, error: taskError)
        } else {
            handleFileSuccess(jobId: jobId, fileKey: fileKey)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.withLock { sessionFinishedEvents = true }
        flushBackgroundCompletionIfReady()
    }

    private func handleFileSuccess(jobId: String, fileKey: String, reconciled: Bool = false) {
        var snapshot: JobLedger?
        var doneFiles = 0
        var totalExpected = 0
        var doneParts = 0
        var totalParts = 0
        var isPart = false
        var localToRemove: String?
        var cb: Callbacks?
        var progressSnap: UploadProgress?
        var pendingReceiptNums: [Int]?
        var allDone = false
        let now = CFAbsoluteTimeGetCurrent()

        lock.withLock {
            guard var ledger = ledgers[jobId], !ledger.submitted, ledger.failedMessage == nil,
                  var entry = ledger.files[fileKey], entry.state != .done else { return }
            let entryBytes = entry.resolvedBytes
            entry.state = .done
            localToRemove = entry.localPath
            isPart = entry.isPart
            ledger.files[fileKey] = entry
            ledgers[jobId] = ledger
            snapshot = ledger
            cb = callbacks[jobId]

            var rt = runtimes[jobId] ?? rebuildRuntimeLocked(for: ledger)
            rt.inFlightKeys.remove(fileKey)
            rt.backingOffKeys.remove(fileKey)
            rt.inFlightSent.removeValue(forKey: fileKey)
            let start = rt.taskStartTimes.removeValue(forKey: fileKey)
            if !reconciled, let start {
                rt.window.recordSuccess(bytes: entryBytes, duration: max(0.001, now - start))
            }
            rt.doneBytes += entryBytes
            if isPart { rt.doneParts += 1 }
            rt.lastProgressAt = now
            rt.lastEmitAt = now
            if rt.backingOffKeys.isEmpty { rt.activeStage = .uploading }
            runtimes[jobId] = rt
            progressSnap = rt.progressSnapshot()

            doneFiles = ledger.files.values.filter { $0.state == .done }.count
            totalExpected = max(ledger.expectedCount, ledger.files.count)
            if isPart {
                doneParts = ledger.files.values.filter { $0.isPart && $0.state == .done }.count
                totalParts = max(rt.totalParts, ledger.videoComplete?.totalParts ?? doneParts)
            }
            if ledger.trackPhotoReceipt {
                let allNums = Set(ledger.files.values.compactMap(\.photoNumber))
                let maxPhoto = max(allNums.max() ?? 0, ledger.isChunked == true ? allNums.count : ledger.expectedCount)
                var doneNums = Set<Int>()
                for num in 1...max(1, maxPhoto) {
                    let group = ledger.files.values.filter { $0.photoNumber == num }
                    if !group.isEmpty && group.allSatisfy({ $0.state == .done }) {
                        doneNums.insert(num)
                    }
                }
                pendingReceiptNums = (1...max(1, maxPhoto)).filter { !doneNums.contains($0) }
            }
            allDone = Self.allFilesUploaded(ledger)
        }

        if let localToRemove {
            ioQueue.async { try? FileManager.default.removeItem(atPath: localToRemove) }
        }
        if let pendingReceiptNums {
            try? PhotoUploadReceipt.write(pendingReceiptNums, job: jobId)
        }
        if let snapshot { saveLedger(snapshot) }

        if isPart {
            cb?.onPartDone?(doneParts, totalParts)
        } else {
            cb?.onFileDone?(doneFiles, totalExpected)
        }
        if let progressSnap {
            cb?.onProgress?(progressSnap)
        }
        if allDone {
            maybeFinalize(jobId: jobId)
        } else {
            pumpQueue(jobId: jobId)
        }
    }

    private func handleFileFailure(jobId: String, fileKey: String, error: Error) {
        var retryAttempt: Int?
        var maxAttempts = 4
        var photoNumber: Int?
        var isPart = false
        var partIndex: Int?
        var partRemoteName: String?
        var expectedPartBytes: Int64 = 0
        var isLiveMov = false
        var isCover = false
        var cb: Callbacks?
        var retryProgress: UploadProgress?
        var snapshot: JobLedger?
        var relayURL: URL?

        let relayErr = error as? RelayError
        let retryable = relayErr?.interruptedUpload == true

        lock.withLock {
            guard var ledger = ledgers[jobId], !ledger.submitted, ledger.failedMessage == nil,
                  var entry = ledger.files[fileKey], entry.state != .done else { return }
            cb = callbacks[jobId]
            photoNumber = entry.photoNumber
            isPart = entry.isPart
            partIndex = entry.partIndex
            partRemoteName = entry.partFileKey ?? "video.mp4"
            expectedPartBytes = entry.resolvedBytes
            maxAttempts = entry.resolvedMaxAttempts
            isLiveMov = entry.name.hasSuffix(".mov") || entry.partFileKey?.hasSuffix(".mov") == true
            isCover = entry.name == "cover.jpg" || entry.partFileKey == "cover.jpg"
            relayURL = ledger.relayURL

            var rt = runtimes[jobId] ?? rebuildRuntimeLocked(for: ledger)
            rt.inFlightKeys.remove(fileKey)
            rt.inFlightSent.removeValue(forKey: fileKey)
            rt.taskStartTimes.removeValue(forKey: fileKey)

            if retryable && entry.attempt < maxAttempts {
                entry.attempt += 1
                entry.state = .pending
                ledger.files[fileKey] = entry
                ledgers[jobId] = ledger
                retryAttempt = entry.attempt
                snapshot = ledger

                rt.window.recordFailure()
                rt.backingOffKeys.insert(fileKey)
                let delay = Relay.retryDelay(for: entry.attempt)
                let partNum = entry.partIndex.map { $0 + 1 }
                let totalP = rt.totalParts > 0 ? rt.totalParts : nil
                rt.activeStage = .retrying(
                    part: partNum, totalParts: totalP,
                    attempt: entry.attempt, maxAttempts: maxAttempts,
                    waitSeconds: Int(delay.rounded())
                )
                rt.lastEmitAt = CFAbsoluteTimeGetCurrent()
                runtimes[jobId] = rt
                retryProgress = rt.progressSnapshot()
            } else {
                entry.state = .failed
                ledger.files[fileKey] = entry
                ledgers[jobId] = ledger
                runtimes[jobId] = rt
            }
        }

        if let attempt = retryAttempt {
            if let snapshot { saveLedger(snapshot) }
            if let num = photoNumber {
                cb?.onRetry?(num, attempt)
            }
            if let retryProgress {
                cb?.onProgress?(retryProgress)
            }
            let delay = Relay.retryDelay(for: attempt)
            let tKey = Self.taskKey(jobId: jobId, fileKey: fileKey)

            let retryTask = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                var bgTask = UIBackgroundTaskIdentifier.invalid
                bgTask = await MainActor.run {
                    UIApplication.shared.beginBackgroundTask(withName: "pubflow-bg-retry") {
                        UIApplication.shared.endBackgroundTask(bgTask)
                    }
                }
                defer {
                    Task { @MainActor in
                        if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
                    }
                    self.lock.withLock { _ = self.retryTasks.removeValue(forKey: tKey) }
                }
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }

                // Server reconciliation for chunked parts: if the part already landed before the disconnect, skip re-upload!
                if isPart, let pIdx = partIndex, let rName = partRemoteName, let baseURL = relayURL,
                   let ledgerNow = self.lock.withLock({ self.ledgers[jobId] }),
                   !ledgerNow.submitted, ledgerNow.failedMessage == nil,
                   let token = self.resolveToken(for: ledgerNow) {
                    let probeRelay = Relay(cfg: RelayConfig(url: baseURL, token: token, publisher: ledgerNow.publisherId))
                    if let have = await probeRelay.uploadedParts(job: jobId, name: rName),
                       let gotBytes = have[pIdx], Int64(gotBytes) == expectedPartBytes {
                        self.handleFileSuccess(jobId: jobId, fileKey: fileKey, reconciled: true)
                        return
                    }
                }

                guard !Task.isCancelled else { return }
                var shouldPump = false
                self.lock.withLock {
                    guard let ledger = self.ledgers[jobId], !ledger.submitted, ledger.failedMessage == nil,
                          var rt = self.runtimes[jobId] else { return }
                    rt.backingOffKeys.remove(fileKey)
                    if !rt.pendingKeys.contains(fileKey) && !rt.inFlightKeys.contains(fileKey) {
                        rt.pendingKeys.insert(fileKey, at: 0)
                    }
                    if rt.backingOffKeys.isEmpty { rt.activeStage = .uploading }
                    self.runtimes[jobId] = rt
                    shouldPump = true
                }
                if shouldPump {
                    self.pumpQueue(jobId: jobId)
                }
            }
            lock.withLock {
                retryTasks[tKey]?.cancel()
                retryTasks[tKey] = retryTask
            }
            return
        }

        // Map terminal error identically to PublishSheet / Relay semantics.
        let mappedError: Error
        if isPart, case .http(let code, _)? = relayErr, code == 404 || code == 405 {
            mappedError = ClipRelayError.noParts(file: partRemoteName ?? "video.mp4", code: code)
        } else if isPart, !isCover, !isLiveMov, relayErr?.interruptedUpload == true {
            mappedError = ClipRelayError.interrupted(maxAttempts)
        } else if isCover, case .http(404, _)? = relayErr {
            mappedError = ClipRelayError.oldRelay
        } else if isLiveMov, case .http(404, _)? = relayErr {
            mappedError = LivePhoto.Failure.oldRelay
        } else if let num = photoNumber, let rErr = relayErr {
            let reason = rErr.interruptedUpload
                ? "补传 \(maxAttempts) 次仍未传完。请检查网络后重新发布。"
                : "上传失败。" + RouteFailure.say(rErr, way: .server, name: "")
            mappedError = PhotoTransferError(number: num, reason: reason)
        } else {
            mappedError = error
        }
        failJob(jobId, error: mappedError)
    }
}

/// Batch-scoped single-flight cache of rendered publish JPEGs.
/// When a multi-platform post publishes the same photos with identical `(style, aspect, quality, edits, signature)`
/// to e.g. 小红书 + 抖音 + 公众号, each photo is loaded, rendered, and JPEG-encoded once and hard-linked into every
/// platform's staging directory in <0.1 ms.
actor PublishRenderCache {
    struct Key: Hashable, Sendable {
        let itemID: String
        let index: Int
        let w: Int
        let h: Int
        let geo: Geo
        let adjust: Adjust?
        let seed: Int
        let style: FrameStyle
        let aspect: PostAspect
        let full: Bool
        let live: Bool
        let signature: SignatureSettings
    }

    private let dir: URL
    private var tasks: [Key: Task<URL?, Never>] = [:]
    private var counter = 0

    init() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-rcache-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// Returns a rendered JPEG at `dest` (hard-linked from the batch cache, or rendered once via `produce`).
    func materialize(key: Key, to dest: URL, produce: @escaping @Sendable (URL) async -> Bool) async -> Bool {
        let task: Task<URL?, Never>
        if let existing = tasks[key] {
            task = existing
        } else {
            counter += 1
            let slot = dir.appendingPathComponent("c-\(counter).jpg")
            let created = Task<URL?, Never> {
                let ok = await produce(slot)
                return ok ? slot : nil
            }
            tasks[key] = created
            task = created
        }
        guard let cached = await task.value else { return false }
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
        do {
            try fm.linkItem(at: cached, to: dest)
            return true
        } catch {
            do {
                try fm.copyItem(at: cached, to: dest)
                return true
            } catch {
                return false
            }
        }
    }

    func cleanup() {
        tasks.removeAll()
        try? FileManager.default.removeItem(at: dir)
    }

    deinit {
        try? FileManager.default.removeItem(at: dir)
    }
}
