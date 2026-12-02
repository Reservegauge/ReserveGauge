import Foundation

// In-memory transport permits exact delayed/duplicate/out-of-order responses;
// the client state machine and rate-limit decoder are production implementations.
final class CodexProcessManager {
    var onLine: ((String) -> Void)?
    private let lock = NSLock()
    private var sent: [[String: Any]] = []
    var messages: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return sent }
    func start() -> Bool { true }
    func stop() {}
    func send(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        sent.append(try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any])
    }
    func receive(_ message: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: message)
        onLine?(String(decoding: data, as: UTF8.self))
    }
    func requests(_ method: String) -> [[String: Any]] { messages.filter { $0["method"] as? String == method } }
}

@main enum CodexClientTests {
    static func main() {
        var checks = 0, failures = 0
        func check(_ name: String, _ pass: Bool) {
            checks += 1; if !pass { failures += 1 }
            print("\(pass ? "PASS" : "FAIL") · \(name)")
        }
        func accountUse(_ json: String) -> Double? {
            let payload = try! JSONDecoder().decode(CodexRateLimitsPayload.self, from: Data(json.utf8))
            return payload.allBuckets.first?.primary?.usedPercent
        }
        check("keyed fallback selects the account quota", accountUse(#"{"rateLimitsByLimitId":{"spark":{"primary":{"usedPercent":5}},"codex":{"primary":{"usedPercent":80}}}}"#) == 80)
        check("model-only quota is never presented as the account quota", accountUse(#"{"rateLimitsByLimitId":{"spark":{"primary":{"usedPercent":5}}}}"#) == nil)
        check("top-level quota takes precedence", accountUse(#"{"rateLimits":{"primary":{"usedPercent":30}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":80}}}}"#) == 30)
        check("model notification cannot override the keyed account", accountUse(#"{"rateLimits":{"limitId":"spark","primary":{"usedPercent":2}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":80}}}}"#) == 80)
        let manager = CodexProcessManager(), client: CodexAppServerClient
        client = CodexAppServerClient(manager: manager)
        var readings = 0, errors = 0
        var last: CodexRateLimitsPayload?
        client.onRateLimits = { last = $0; readings += 1 }
        client.onRateLimitsError = { _ in errors += 1 }
        let quota: [String: Any] = ["rateLimits": ["primary": ["usedPercent": 25, "windowDurationMins": 300]]]
        check("client starts", client.start())
        let initializationID = manager.requests("initialize").last!["id"]!
        manager.receive(["method": "account/rateLimits/updated", "params": quota])
        check("pre-handshake notifications are ignored", readings == 0)
        readings = 0 // Keep later checks independent of this negative case.
        manager.receive(["id": initializationID, "result": [:]])
        check("handshake issues one initial quota request", manager.requests("account/rateLimits/read").count == 1)
        manager.receive(["id": initializationID, "result": [:]])
        check("duplicate initialize does not restart the handshake", manager.requests("initialized").count == 1)
        manager.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": ["limitId": "spark", "primary": ["usedPercent": 3]]]])
        check("model-only notification leaves account health and readings untouched", readings == 0 && errors == 0)
        let requestID = manager.requests("account/rateLimits/read").last!["id"]!
        DispatchQueue.concurrentPerform(iterations: 1000) { _ in client.requestRateLimits() }
        let requestCount = manager.requests("account/rateLimits/read").count
        check("concurrent polls share one in-flight request", requestCount == 1)
        print("MEASURE · 1000 concurrent polls while waiting: \(requestCount) quota requests including initial")
        manager.receive(["id": requestID, "result": quota])
        check("the pending response is still accepted", readings == 1)
        manager.receive(["id": requestID, "result": quota])
        check("duplicate quota responses are ignored", readings == 1)
        client.requestRateLimits()
        let nextID = manager.requests("account/rateLimits/read").last!["id"]!
        manager.receive(["id": nextID, "error": ["message": "synthetic failure"]])
        check("quota failure reports exactly once", errors == 1)
        let countAfterFailure = manager.requests("account/rateLimits/read").count
        client.requestRateLimits()
        check("failed requests release the in-flight slot", manager.requests("account/rateLimits/read").count == countAfterFailure + 1)
        let preResetID = manager.requests("account/rateLimits/read").last!["id"]!
        client.pauseQuotaForHistoryReset()
        manager.receive(["method": "account/rateLimits/updated", "params": quota])
        check("updates cannot rewrite quota while history is being erased", readings == 1)
        client.resumeQuotaAfterHistoryReset()
        let freshID = manager.requests("account/rateLimits/read").last!["id"]!
        manager.receive(["id": preResetID, "result": quota])
        check("reset issues a fresh read and ignores the old reply", freshID as? Int != preResetID as? Int && readings == 1)
        manager.receive(["id": freshID, "result": quota])
        check("the post-reset read restores current quota", readings == 2)
        client.requestRateLimits()
        let lateID = manager.requests("account/rateLimits/read").last!["id"]!
        client.stop()
        let countAtStop = manager.messages.count, readingsAtStop = readings
        client.requestAccount(); client.requestRateLimits()
        manager.receive(["id": lateID, "result": quota])
        manager.receive(["method": "account/rateLimits/updated", "params": quota])
        check("stopped client sends no further requests", manager.messages.count == countAtStop)
        check("late responses cannot publish after stop", readings == readingsAtStop)
        let handshakesBeforeRestart = manager.requests("initialized").count
        check("restart starts a new handshake", client.start())
        manager.receive(["id": initializationID, "result": [:]])
        check("old handshake cannot initialize a restarted client", manager.requests("initialized").count == handshakesBeforeRestart)
        let restartedID = manager.requests("initialize").last!["id"]!
        manager.receive(["id": restartedID, "error": ["message": "initialization refused"]])
        check("handshake errors enter the existing recovery path", errors == 2)
        _ = client.start()
        manager.receive(["id": manager.requests("initialize").last!["id"]!, "result": [:]])
        let weekly: [String: Any] = ["usedPercent": 25, "windowDurationMins": 10080]
        let weeklyPayload = ["rateLimits": ["primary": weekly]]
        manager.receive(["method": "account/rateLimits/updated", "params": weeklyPayload])
        check("a weekly-only notification cannot retire an account window", last?.hasFiveHourLimit == nil)
        manager.receive(["id": manager.requests("account/rateLimits/read").last!["id"]!, "result": weeklyPayload])
        check("full account read confirms a weekly-only plan regardless of plan name", last?.hasFiveHourLimit == false)
        client.requestRateLimits()
        manager.receive(["id": manager.requests("account/rateLimits/read").last!["id"]!,
            "result": ["rateLimits": ["primary": weekly, "secondary": ["windowDurationMins": 300]]]])
        check("an unpopulated short window cannot establish absence", last?.hasFiveHourLimit == nil)
        client.requestRateLimits()
        manager.receive(["id": manager.requests("account/rateLimits/read").last!["id"]!, "result": quota])
        check("full read detects five-hour quota from the reported duration", last?.hasFiveHourLimit == true)
        client.stop()
        print("\n\(checks - failures)/\(checks) client lifecycle checks passed.")
        exit(failures == 0 ? 0 : 1)
    }
}
