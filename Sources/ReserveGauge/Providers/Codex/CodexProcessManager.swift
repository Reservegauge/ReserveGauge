import Foundation

/// Spawns and supervises `codex app-server`, exposing line-delimited stdio.
/// Live JSON-RPC wiring is handled by CodexAppServerClient.
final class CodexProcessManager: @unchecked Sendable {
    private var process: Process?
    // Fresh pipes per start(): a Pipe whose write end fed a dead process
    // cannot be reused, so restarting the app-server needs new ones.
    private var stdinPipe = Pipe()
    private var stdoutPipe = Pipe()
    private let queue = DispatchQueue(label: "reservegauge.codex.process")

    /// Called with each line emitted on stdout.
    var onLine: ((String) -> Void)?
    var onTerminate: (() -> Void)?

    private(set) var isRunning = false

    static func codexPath() -> String? { Shell.which("codex") }

    func start() -> Bool {
        guard let path = Self.codexPath() else {
            AppLogger.shared.warn("Codex not found in PATH")
            return false
        }
        if isRunning { stop() }
        stdinPipe = Pipe()
        stdoutPipe = Pipe()
        // A child can close stdin before its termination callback arrives.
        // Convert that race into a write error instead of terminating our app.
        guard fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            AppLogger.shared.error("Failed to configure Codex input pipe")
            return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["app-server"]
        p.standardInput = stdinPipe
        p.standardOutput = stdoutPipe
        // Diagnostics are deliberately not retained (they may contain account
        // data). An unread pipe can fill and deadlock the quota transport.
        p.standardError = FileHandle.nullDevice

        // A JSON-RPC message larger than one pipe read arrives split across
        // callbacks; only complete newline-terminated lines are dispatched and
        // the tail is carried over, otherwise both halves fail to parse.
        var pending = Data()
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            pending.append(data)
            while let nl = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let lineData = pending.subdata(in: pending.startIndex..<nl)
                pending.removeSubrange(pending.startIndex...nl)
                if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
                    self?.onLine?(line)
                }
            }
        }

        p.terminationHandler = { [weak self] _ in
            self?.isRunning = false
            self?.onTerminate?()
        }

        do {
            try p.run()
            process = p
            isRunning = true
            AppLogger.shared.info("codex app-server started")
            return true
        } catch {
            AppLogger.shared.error("Failed to start codex app-server: \(error.localizedDescription)")
            return false
        }
    }

    /// Write a single JSON-RPC message followed by a newline.
    func send(_ json: String) {
        queue.async { [weak self] in
            guard let self, self.isRunning,
                  let data = (json + "\n").data(using: .utf8) else { return }
            do {
                try self.stdinPipe.fileHandleForWriting.write(contentsOf: data)
            } catch {
                AppLogger.shared.warn("Codex input pipe write failed; provider recovery will retry")
            }
        }
    }

    func stop() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil   // intentional stop: don't fire onTerminate
        process?.terminate()
        process = nil
        isRunning = false
    }
}
