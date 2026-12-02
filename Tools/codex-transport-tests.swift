import Foundation

// Only executable resolution and logging are replaced. The process manager,
// client and quota decoder below are production sources, compiled unchanged.
enum Shell {
    static func which(_ name: String) -> String? {
        precondition(name == "codex")
        return CommandLine.arguments[1]
    }
}
final class AppLogger {
    static let shared = AppLogger()
    func info(_ message: String) {}
    func warn(_ message: String) {}
    func error(_ message: String) { print("TEST LOG · \(message)") }
}

@main enum CodexTransportTests {
    static func main() {
        let manager = CodexProcessManager()
        let client = CodexAppServerClient(manager: manager)
        let received = DispatchSemaphore(value: 0)
        let terminated = DispatchSemaphore(value: 0)
        let mode = CommandLine.arguments[2]
        manager.onTerminate = { terminated.signal() }
        client.onRateLimits = { payload in
            guard let bucket = payload.allBuckets.first,
                  bucket.limitName == "Synthetic 🚀",
                  bucket.primary?.usedPercent == 25 else { return }
            received.signal()
        }
        let started = ProcessInfo.processInfo.systemUptime
        if mode == "restart" {
            var recovered = 0
            for _ in 0..<5 {
                guard client.start(),
                      received.wait(timeout: .now() + 3) == .success,
                      terminated.wait(timeout: .now() + 3) == .success,
                      !manager.isRunning else { break }
                recovered += 1
            }
            client.stop()
            print("\(recovered == 5 ? "PASS" : "FAIL") · process exit and fresh-pipe restart: \(recovered)/5 quota deliveries")
            exit(recovered == 5 ? 0 : 1)
        }
        let launched = client.start()
        let passed = launched && received.wait(timeout: .now() + 3) == .success
        client.stop()
        print("\(passed ? "PASS" : "FAIL") · \(mode) transport delivers the quota; elapsed \(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - started))s")
        exit(passed ? 0 : 1)
    }
}
