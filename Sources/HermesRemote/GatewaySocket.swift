import Foundation

struct GatewayError: LocalizedError {
    let code: Int
    let message: String
    var data: [String: Any] = [:]
    var reason: String? { data["reason"] as? String }
    var errorDescription: String? { GatewayError.friendly(reason ?? message) ?? (message.isEmpty ? "Gateway error \(code)" : "\(message) (\(code))") }

    static func friendly(_ r: String) -> String? {
        switch r {
        case "session_busy": return "Hermes is busy with a reply. Try again when it finishes."
        case "fast_unavailable": return "Fast mode isn't available for this model."
        case "unknown_personality": return "That personality doesn't exist."
        case "permission_denied": return "Not allowed from this device."
        case "revision_conflict", "stale_generation": return "The chat changed on another device. Try again."
        default: return nil
        }
    }
}

/// One live-session event from the gateway (`{"method":"event","params":{type, session_id, payload, ...}}`).
struct GatewayEvent {
    let type: String
    let sessionId: String
    let payload: [String: Any]
    let generation: Int?

    func string(_ k: String) -> String? { payload[k] as? String }
}

/// JSON-RPC client for the gateway's `/api/ws` socket — the same live-session protocol Hermes
/// Desktop speaks. Auth: Cloudflare Access service-token headers + the deployment session token.
@MainActor
final class GatewaySocket: NSObject, ObservableObject {
    enum State: Equatable { case disconnected, connecting, connected, failed(String) }

    @Published private(set) var state: State = .disconnected

    private let creds: Credentials
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var listeners: [UUID: (GatewayEvent) -> Void] = [:]
    private var reconnectListeners: [UUID: () -> Void] = [:]
    private var pingTask: Task<Void, Never>?
    private var connectWaiters: [CheckedContinuation<Void, Error>] = []
    private var backoff: Double = 1
    private var wantConnected = false

    init(creds: Credentials) {
        self.creds = creds
    }

    // MARK: Connection

    func ensureConnected() async throws {
        wantConnected = true
        switch state {
        case .connected: return
        case .connecting:
            try await withCheckedThrowingContinuation { connectWaiters.append($0) }
        default:
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                connectWaiters.append(c)
                open()
            }
        }
    }

    func disconnect() {
        wantConnected = false
        teardown(error: GatewayError(code: 0, message: "Disconnected"))
        state = .disconnected
    }

    private func open() {
        guard let base = creds.baseURL, let token = creds.wsToken, !token.isEmpty,
              var comps = URLComponents(url: base.appendingPathComponent("api/ws"), resolvingAgainstBaseURL: false) else {
            fail("Re-pair the app: this pairing has no live-session token.")
            return
        }
        comps.scheme = "wss"
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url else { fail("Bad server URL"); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(creds.cfClientId, forHTTPHeaderField: "CF-Access-Client-Id")
        req.setValue(creds.cfClientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
        req.setValue("hermes-gateway-v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
        let t = s.webSocketTask(with: req)
        t.maximumMessageSize = 64 * 1024 * 1024
        session = s
        task = t
        state = .connecting
        t.resume()
        receive(on: t)
    }

    private func didOpen() {
        state = .connected
        backoff = 1
        let waiters = connectWaiters
        connectWaiters.removeAll()
        waiters.forEach { $0.resume() }
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, let t = self.task else { return }
                t.sendPing { _ in }
            }
        }
        reconnectListeners.values.forEach { $0() }
    }

    private func fail(_ message: String) {
        let err = GatewayError(code: 0, message: message)
        teardown(error: err)
        state = .failed(message)
        let waiters = connectWaiters
        connectWaiters.removeAll()
        waiters.forEach { $0.resume(throwing: err) }
        if wantConnected {
            let delay = backoff
            backoff = min(backoff * 2, 30)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, self.wantConnected, self.state != .connected, self.state != .connecting else { return }
                self.open()
            }
        }
    }

    private func teardown(error: Error) {
        pingTask?.cancel()
        pingTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        let waiting = pending
        pending.removeAll()
        waiting.values.forEach { $0.resume(throwing: error) }
    }

    private func receive(on t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.task === t else { return }
                switch result {
                case .failure(let err):
                    self.fail(Self.describe(err, response: t.response))
                case .success(let msg):
                    switch msg {
                    case .string(let s): self.handle(Data(s.utf8))
                    case .data(let d): self.handle(d)
                    @unknown default: break
                    }
                    self.receive(on: t)
                }
            }
        }
    }

    private static func describe(_ err: Error, response: URLResponse?) -> String {
        if let http = response as? HTTPURLResponse {
            switch http.statusCode {
            case 401, 403: return "Access denied (\(http.statusCode)). Re-pair the app."
            case 502, 503, 530: return "Your PC isn't reachable (\(http.statusCode))."
            default: break
            }
        }
        return err.localizedDescription
    }

    // MARK: Frames

    private func handle(_ data: Data) {
        guard let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let id = msg["id"] as? Int, let cont = pending.removeValue(forKey: id) {
            if let err = msg["error"] as? [String: Any] {
                let data = (err["data"] as? [String: Any]) ?? [:]
                cont.resume(throwing: GatewayError(code: err["code"] as? Int ?? -1,
                                                   message: (data["reason"] as? String) ?? (err["message"] as? String) ?? "",
                                                   data: data))
            } else {
                cont.resume(returning: (msg["result"] as? [String: Any]) ?? [:])
            }
            return
        }
        if let method = msg["method"] as? String {
            if method == "event", let p = msg["params"] as? [String: Any] {
                let ev = GatewayEvent(type: p["type"] as? String ?? "",
                                      sessionId: p["session_id"] as? String ?? "",
                                      payload: p["payload"] as? [String: Any] ?? [:],
                                      generation: p["execution_generation"] as? Int)
                listeners.values.forEach { $0(ev) }
            } else if let reqId = msg["id"] {
                // A server→client request we don't serve: decline so the gateway doesn't wait on us.
                let reply: [String: Any] = ["jsonrpc": "2.0", "id": reqId,
                                            "error": ["code": -32601, "message": "not supported on iPhone"]]
                send(reply)
            }
        }
    }

    private func send(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(s)) { _ in }
    }

    func call(_ method: String, _ params: [String: Any] = [:], timeout: Double = 30) async throws -> [String: Any] {
        try await ensureConnected()
        let id = nextId
        nextId += 1
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            send(frame)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self, let c = self.pending.removeValue(forKey: id) else { return }
                c.resume(throwing: GatewayError(code: 0, message: "\(method) timed out"))
            }
        }
    }

    // MARK: Subscriptions

    @discardableResult
    func onEvent(_ fn: @escaping (GatewayEvent) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = fn
        return id
    }

    @discardableResult
    func onReconnect(_ fn: @escaping () -> Void) -> UUID {
        let id = UUID()
        reconnectListeners[id] = fn
        return id
    }

    func remove(_ id: UUID) {
        listeners.removeValue(forKey: id)
        reconnectListeners.removeValue(forKey: id)
    }
}

extension GatewaySocket: URLSessionWebSocketDelegate {
    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                                didOpenWithProtocol protocol: String?) {
        Task { @MainActor in
            guard self.task === webSocketTask else { return }
            self.didOpen()
        }
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                                didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        Task { @MainActor in
            guard self.task === webSocketTask else { return }
            self.fail("Connection closed (\(closeCode.rawValue))")
        }
    }
}
