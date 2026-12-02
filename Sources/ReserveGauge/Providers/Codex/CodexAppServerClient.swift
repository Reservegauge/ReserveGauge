import Foundation

/// JSON-RPC client for the codex app-server stdio transport, matching the v2
/// protocol (codex-cli 0.137):
///   - the envelope is { id, method, params } with NO "jsonrpc" field;
///   - the connection must `initialize` (clientInfo) then send the `initialized`
///     notification before other requests work;
///   - methods: account/read, account/rateLimits/read;
///   - notifications: account/rateLimits/updated, account/login/completed.
final class CodexAppServerClient: @unchecked Sendable {
    private let manager: CodexProcessManager
    // Polls, process output and start/stop arrive on different queues. Recursive
    // because a handshake dispatches reads and callbacks may request another read.
    private let lock = NSRecursiveLock()
    private var nextId = 1
    private var initializeId = 0
    private var rateLimitsId = 0
    private var quotaPaused = false
    private var initialized = false
    private var active = false

    var onRateLimits: ((CodexRateLimitsPayload) -> Void)?
    var onLoginCompleted: (() -> Void)?
    /// A rate-limits request came back as a JSON-RPC error (e.g. the server's
    /// auth token was invalidated and it can't refresh). Callers should treat
    /// this as "restart the app-server", not ignore it.
    var onRateLimitsError: ((String) -> Void)?

    init(manager: CodexProcessManager) {
        self.manager = manager
        self.manager.onLine = { [weak self] line in self?.handle(line: line) }
    }

    func start() -> Bool {
        lock.lock(); defer { lock.unlock() }
        active = false
        quotaPaused = false
        initialized = false
        rateLimitsId = 0
        guard manager.start() else { return false }
        active = true
        // Begin the handshake; reads are issued once initialize returns.
        initializeId = allocId()
        sendRequest(id: initializeId, method: "initialize",
                    params: ["clientInfo": ["name": "ReserveGauge", "version": "0.1.0"]])
        return true
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        active = false
        quotaPaused = false
        initialized = false
        rateLimitsId = 0
        manager.stop()
    }

    func requestRateLimits() {
        lock.lock(); defer { lock.unlock() }
        // One outstanding read: replacing its id used to discard delayed replies
        // and create redundant requests. Stop/restart clears a wedged read.
        guard active, initialized, !quotaPaused, rateLimitsId == 0 else { return }
        rateLimitsId = allocId()
        sendRequest(id: rateLimitsId, method: "account/rateLimits/read", params: [:])
    }

    // handle(line:) holds this same lock through onRateLimits and the store write.
    // Drain an in-progress ingest and invalidate its outstanding RPC before erasing history.
    func pauseQuotaForHistoryReset() {
        lock.lock(); defer { lock.unlock() }
        quotaPaused = true
        rateLimitsId = 0
    }

    func resumeQuotaAfterHistoryReset() {
        lock.lock(); defer { lock.unlock() }
        quotaPaused = false
        requestRateLimits()
    }

    func requestAccount() {
        lock.lock(); defer { lock.unlock() }
        guard active, initialized else { return }
        sendRequest(id: allocId(), method: "account/read", params: [:])
    }

    // MARK: - Transport

    private func allocId() -> Int {
        lock.lock(); defer { lock.unlock() }
        let id = nextId; nextId += 1; return id
    }

    private func sendRequest(id: Int, method: String, params: [String: Any]) {
        emit(["id": id, "method": method, "params": params])
    }

    private func sendNotification(method: String, params: [String: Any] = [:]) {
        emit(["method": method, "params": params])
    }

    private func emit(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: data, encoding: .utf8) else { return }
        manager.send(str)
    }

    private func handle(line: String) {
        lock.lock(); defer { lock.unlock() }
        guard active else { return }
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        // Response to one of our requests.
        if let idValue = obj["id"] as? Int {
            if idValue == initializeId, !initialized {
                if let error = obj["error"] as? [String: Any] {
                    onRateLimitsError?((error["message"] as? String) ?? "app-server initialization failed")
                } else if obj["result"] is [String: Any] {
                    initialized = true
                    sendNotification(method: "initialized")
                    requestRateLimits()
                    requestAccount()
                }
            } else if rateLimitsId != 0, idValue == rateLimitsId {
                rateLimitsId = 0
                if let error = obj["error"] as? [String: Any] {
                    let message = (error["message"] as? String) ?? "unknown app-server error"
                    onRateLimitsError?(message)
                } else {
                    decodeRateLimits(from: obj["result"])
                }
            }
            return
        }

        // Server notification.
        if initialized, let method = obj["method"] as? String {
            switch method {
            case "account/rateLimits/updated":
                guard !quotaPaused else { return }
                decodeRateLimits(from: obj["params"], update: true)
            case "account/login/completed":
                onLoginCompleted?()
            default:
                break
            }
        }
    }

    private func decodeRateLimits(from any: Any?, update: Bool = false) {
        guard let any,
              JSONSerialization.isValidJSONObject(any),
              let data = try? JSONSerialization.data(withJSONObject: any),
              var payload = try? JSONDecoder().decode(CodexRateLimitsPayload.self, from: data)
        else { return }
        // A model-only notification does not invalidate the last account poll.
        if update && payload.allBuckets.isEmpty { return }
        payload.isFullAccountRead = !update
        onRateLimits?(payload)
    }
}
