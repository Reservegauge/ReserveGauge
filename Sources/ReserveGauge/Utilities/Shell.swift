import Foundation
import Darwin

/// Thin wrapper for launching external processes. Output is drained while the
/// child runs, so pipe capacity cannot turn a large response into a deadlock.
enum Shell {
    struct Result {
        var exitCode: Int32
        var stdout: String
        var stderr: String
    }

    /// Search the inherited PATH, then common GUI-app install locations.
    /// Do not launch a login shell (or a child process) during discovery.
    static func which(_ tool: String) -> String? {
        guard !tool.isEmpty, !tool.contains("/") else { return nil }
        let inherited = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
        let candidates = inherited + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let fm = FileManager.default
        for dir in candidates where dir.hasPrefix("/") {
            let path = (dir as NSString).appendingPathComponent(tool)
            var directory: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue,
               fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    /// Timeout covers both the child and any inherited output pipes. A timeout
    /// returns status 124; launching or reaping failures return nil.
    @discardableResult
    static func run(_ launchPath: String, _ args: [String], timeout: TimeInterval? = nil) -> Result? {
        let outPipe = Pipe(), errPipe = Pipe()
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        // An explicitly owned process group lets a timed-out command and its
        // descendants be stopped together, even if the parent has already exited.
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, outPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, errPipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO) == 0 else { return nil }
        let outFD = outPipe.fileHandleForReading.fileDescriptor
        let errFD = errPipe.fileHandleForReading.fileDescriptor
        guard fcntl(outFD, F_SETFL, fcntl(outFD, F_GETFL) | O_NONBLOCK) == 0,
              fcntl(errFD, F_SETFL, fcntl(errFD, F_GETFL) | O_NONBLOCK) == 0 else { return nil }
        var argv = ([launchPath] + args).map { strdup($0) } + [nil]
        var environment = ProcessInfo.processInfo.environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { argv.forEach { free($0) }; environment.forEach { free($0) } }
        var pid: pid_t = 0
        let error = posix_spawn(&pid, launchPath, &actions, &attributes, &argv, &environment)
        guard error == 0 else {
            AppLogger.shared.error("Shell.run failed (errno \(error))")
            return nil
        }
        outPipe.fileHandleForWriting.closeFile()
        errPipe.fileHandleForWriting.closeFile()
        defer {
            outPipe.fileHandleForReading.closeFile()
            errPipe.fileHandleForReading.closeFile()
        }
        var stdout = Data(), stderr = Data()
        var outOpen = true, errOpen = true, exited = false, timedOut = false
        var status: Int32 = 0
        let deadline = timeout.map { ProcessInfo.processInfo.systemUptime + max(0, $0) }

        // Limit each drain so a continuously writing process cannot prevent the
        // deadline check or starve the other pipe.
        func drain(_ fd: Int32, into data: inout Data, open: inout Bool) {
            guard open else { return }
            var buffer = [UInt8](repeating: 0, count: 8192)
            for _ in 0..<8 {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 { data.append(contentsOf: buffer.prefix(count)) }
                else if count == 0 { open = false; return }
                else if errno == EINTR { continue }
                else { if errno != EAGAIN && errno != EWOULDBLOCK { open = false }; return }
            }
        }

        while !exited || outOpen || errOpen {
            drain(outFD, into: &stdout, open: &outOpen)
            drain(errFD, into: &stderr, open: &errOpen)
            if !exited { exited = waitpid(pid, &status, WNOHANG) == pid }
            if exited && !outOpen && !errOpen { break }
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline {
                timedOut = true
                _ = kill(-pid, SIGKILL)
                let reapDeadline = ProcessInfo.processInfo.systemUptime + 1
                while !exited && ProcessInfo.processInfo.systemUptime < reapDeadline {
                    exited = waitpid(pid, &status, WNOHANG) == pid
                    if !exited { usleep(1_000) }
                }
                drain(outFD, into: &stdout, open: &outOpen)
                drain(errFD, into: &stderr, open: &errOpen)
                break
            }
            var descriptors = [pollfd(fd: outOpen ? outFD : -1, events: Int16(POLLIN), revents: 0),
                               pollfd(fd: errOpen ? errFD : -1, events: Int16(POLLIN), revents: 0)]
            let remaining = deadline.map { max(0, ($0 - ProcessInfo.processInfo.systemUptime) * 1000) } ?? 20
            _ = poll(&descriptors, nfds_t(descriptors.count), Int32(min(20, remaining)))
        }
        guard exited else {
            AppLogger.shared.error("Shell.run timed out before task termination was confirmed")
            return nil
        }
        let exitCode = status & 0x7f == 0 ? (status >> 8) & 0xff : status & 0x7f
        return Result(exitCode: timedOut ? 124 : exitCode,
                      stdout: String(decoding: stdout, as: UTF8.self),
                      stderr: String(decoding: stderr, as: UTF8.self))
    }
}
