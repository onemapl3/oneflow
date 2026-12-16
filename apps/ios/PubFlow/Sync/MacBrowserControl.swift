#if targetEnvironment(macCatalyst)
import Darwin
import Foundation

/// The local publishing browser. The relay paired to an older worker only carries a
/// permission flag, so the Mac checks the named space before mirroring it to iCloud.
enum MacBrowserControl {
    static func check() async -> String? {
        guard let script = Bundle.main.url(forResource: "control", withExtension: "mjs") else { return nil }
        return await Task.detached(priority: .utility) { probe(script) }.value
    }

    private static func probe(_ script: URL) -> String? {
        let binary = NSHomeDirectory() + "/.local/bin/ego-browser"
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fd = open(output.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd); try? FileManager.default.removeItem(at: output) }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, script.path, O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, fd, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, fd, STDERR_FILENO) == 0 else { return nil }
        var args = [strdup(binary), strdup("nodejs"), nil]
        defer { args.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, binary, &actions, nil, &args, environ) == 0 else { return nil }
        var status: Int32 = 0
        for _ in 0..<100 {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
                if let result = text.components(separatedBy: .newlines).last(where: { $0.hasPrefix("ONEFLOW_CONTROL ") }) {
                    let value = String(result.dropFirst("ONEFLOW_CONTROL ".count))
                    if value == "ready" || value == "reclaimed" { return value }
                }
                if let match = text.firstMatch(of: /A browser permission prompt for ([^\r\n]{1,80}) has appeared\./) {
                    return "permission_prompt:" + String(match.1)
                }
                return text.contains("ONEFLOW_CONTROL browser_in_use") ? "browser_in_use" : nil
            }
            if waited < 0 && errno != EINTR { return nil }
            usleep(50_000)
        }
        kill(pid, SIGKILL)
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return nil
    }
}
#endif
