#if targetEnvironment(macCatalyst)
import Darwin
import Foundation

/// Runs a program the Mac build carries (agent-browser) and gives back what it printed. Mac Catalyst has no `Process`, so
/// this is posix_spawn with pipes: only stdin, stdout and stderr are handed to the child (POSIX_SPAWN_CLOEXEC_DEFAULT), the
/// environment is the one given (never the app's own: no proxy or fake home leaks in), and the run ends when the program
/// exits, not when its pipes close (agent-browser leaves a daemon behind that may hold them).
enum Spawn {
    struct Result: Sendable {
        let code: Int32
        let out: String
        let err: String
        let timedOut: Bool
        var ok: Bool { code == 0 && !timedOut }
        /// The last line that says something, for a message.
        var lastLine: String {
            (err + "\n" + out).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty } ?? ""
        }
    }

    /// `input`: written to stdin, then closed. `timeout`: seconds until SIGTERM (SIGKILL two seconds later).
    static func run(_ executable: String, _ arguments: [String], environment: [String: String], input: Data? = nil,
                    timeout: TimeInterval = 60) async -> Result {
        await withCheckedContinuation { (done: CheckedContinuation<Result, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(returning: runBlocking(executable, arguments, environment: environment, input: input, timeout: timeout))
            }
        }
    }

    private static func runBlocking(_ executable: String, _ arguments: [String], environment: [String: String], input: Data?,
                                    timeout: TimeInterval) -> Result {
        var inPipe: [Int32] = [-1, -1], outPipe: [Int32] = [-1, -1], errPipe: [Int32] = [-1, -1]
        guard pipe(&inPipe) == 0, pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            return Result(code: -1, out: "", err: "无法创建管道", timedOut: false)
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Only 0, 1 and 2 reach the child; its own process group, so a timeout can end what it started too.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        close(inPipe[0]); close(outPipe[1]); close(errPipe[1])
        guard status == 0 else {
            close(inPipe[1]); close(outPipe[0]); close(errPipe[0])
            return Result(code: -1, out: "", err: "无法启动 \((executable as NSString).lastPathComponent)：\(String(cString: strerror(status)))",
                          timedOut: false)
        }

        let outBox = Collected(), errBox = Collected()
        let readers = DispatchGroup()
        for (fd, box) in [(outPipe[0], outBox), (errPipe[0], errBox)] {
            // Non-blocking, so a pipe a daemon still holds open is left once the program itself is gone.
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            readers.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { readers.leave() }
                var buffer = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = read(fd, &buffer, buffer.count)
                    if n > 0 { box.append(buffer, n); continue }
                    if n == 0 { break }
                    if errno == EAGAIN || errno == EINTR {
                        if box.stopped { break }
                        usleep(20_000)
                        continue
                    }
                    break
                }
                close(fd)
            }
        }
        DispatchQueue.global(qos: .utility).async {
            if let input, !input.isEmpty {
                input.withUnsafeBytes { raw in
                    var off = 0
                    while off < raw.count {
                        let n = write(inPipe[1], raw.baseAddress!.advanced(by: off), raw.count - off)
                        if n <= 0 { break }
                        off += n
                    }
                }
            }
            close(inPipe[1])
        }

        let exited = DispatchSemaphore(value: 0)
        var waitStatus: Int32 = 0
        DispatchQueue.global(qos: .utility).async {
            while waitpid(pid, &waitStatus, 0) == -1 && errno == EINTR {}
            exited.signal()
        }
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            kill(-pid, SIGTERM); kill(pid, SIGTERM)
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(-pid, SIGKILL); kill(pid, SIGKILL)
                exited.wait()
            }
        }
        // What was printed just before the exit is still in the pipes: a moment to read it, then stop.
        usleep(50_000)
        outBox.stop(); errBox.stop()
        readers.wait()
        let code: Int32 = (waitStatus & 0x7f) == 0 ? (waitStatus >> 8) & 0xff : -(waitStatus & 0x7f)
        return Result(code: code, out: outBox.text, err: errBox.text, timedOut: timedOut)
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var done = false
        func append(_ bytes: [UInt8], _ n: Int) { lock.withLock { if data.count < 8 << 20 { data.append(contentsOf: bytes[0..<n]) } } }
        func stop() { lock.withLock { done = true } }
        var stopped: Bool { lock.withLock { done } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }
}
#endif
