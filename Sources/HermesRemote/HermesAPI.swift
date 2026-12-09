import Foundation

struct APIError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? {
        switch status {
        case 401, 403:
            return "Access denied (\(status)). The Cloudflare token or Hermes key is wrong — re-pair the app."
        case 502, 503, 530:
            return "Your PC isn't reachable (\(status)). Is it on, with Hermes and the tunnel running?"
        default:
            return message.isEmpty ? "Server error \(status)" : "\(message) (\(status))"
        }
    }
}

struct SessionInfo: Identifiable, Hashable {
    let id: String
    var title: String?
    var preview: String?
    var lastActive: Double?
    var messageCount: Int?

    var displayTitle: String {
        if let t = title, !t.isEmpty { return t }
        if let p = preview, !p.isEmpty { return p }
        return "New chat"
    }
}

struct HistoryMessage {
    let role: String
    let text: String
    let toolName: String?
}

struct PendingApproval: Equatable {
    let runId: String
    let requestId: String?
    let generation: Int?
    let command: String
    let description: String
    let choices: [String]
}

/// One decoded SSE event from GET /v1/runs/{id}/events.
struct RunEvent {
    let name: String
    let fields: [String: Any]

    func string(_ key: String) -> String? { fields[key] as? String }
}

/// Thin client for the Hermes API server. Every request carries all three credentials:
/// Cloudflare Access service-token headers (checked at Cloudflare's edge before anything
/// reaches the PC) and the Hermes bearer key (checked by Hermes itself).
final class HermesAPI {
    let creds: Credentials
    private let session: URLSession
    private let streamSession: URLSession

    init(creds: Credentials) {
        self.creds = creds
        let cfg = URLSessionConfiguration.ephemeral   // no disk cache of responses
        cfg.timeoutIntervalForRequest = 30
        cfg.httpCookieStorage = nil
        session = URLSession(configuration: cfg)
        let scfg = URLSessionConfiguration.ephemeral
        scfg.timeoutIntervalForRequest = 600          // agent turns can run long; server sends keepalives
        scfg.timeoutIntervalForResource = 60 * 60 * 6
        scfg.httpCookieStorage = nil
        streamSession = URLSession(configuration: scfg)
    }

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) throws -> URLRequest {
        guard let base = creds.baseURL, let url = URL(string: base.absoluteString + path) else {
            throw APIError(status: 0, message: "Bad server URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(creds.cfClientId, forHTTPHeaderField: "CF-Access-Client-Id")
        req.setValue(creds.cfClientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
        req.setValue("Bearer \(creds.apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func json(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        let req = try request(path, method: method, body: body)
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            // Cloudflare Access answers a missing/bad service token with a redirect/HTML login page.
            if let ct = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), ct.contains("text/html"),
               status == 302 || status == 200 || status == 403 {
                throw APIError(status: 403, message: "Blocked by Cloudflare Access")
            }
            throw APIError(status: status, message: Self.errorMessage(obj))
        }
        if obj.isEmpty, let ct = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), ct.contains("text/html") {
            throw APIError(status: 403, message: "Blocked by Cloudflare Access")
        }
        return obj
    }

    private static func errorMessage(_ obj: [String: Any]) -> String {
        if let e = obj["error"] as? [String: Any] { return (e["message"] as? String) ?? (e["code"] as? String) ?? "" }
        if let e = obj["error"] as? String { return e }
        return (obj["detail"] as? String) ?? ""
    }

    // MARK: Connection

    /// Authenticated probe: proves all three layers work end to end.
    func checkConnection() async throws -> String {
        let caps = try await json("/v1/capabilities")
        let model = caps["model"] as? String ?? "hermes-agent"
        return model
    }

    // MARK: Sessions

    func listSessions() async throws -> [SessionInfo] {
        let obj = try await json("/api/sessions?source=api_server&limit=100")
        let rows = obj["data"] as? [[String: Any]] ?? []
        return rows.compactMap { r in
            guard let id = r["id"] as? String else { return nil }
            if (r["hidden"] as? Bool) == true || (r["archived"] as? Bool) == true { return nil }
            return SessionInfo(id: id, title: r["title"] as? String, preview: r["preview"] as? String,
                               lastActive: Self.number(r["last_active"]) ?? Self.number(r["started_at"]),
                               messageCount: r["message_count"] as? Int)
        }
    }

    func createSession() async throws -> SessionInfo {
        let obj = try await json("/api/sessions", method: "POST", body: ["source": "api_server"])
        guard let s = obj["session"] as? [String: Any], let id = s["id"] as? String else {
            throw APIError(status: 0, message: "Unexpected reply creating a chat")
        }
        return SessionInfo(id: id, title: s["title"] as? String, preview: nil, lastActive: Date().timeIntervalSince1970,
                           messageCount: 0)
    }

    func renameSession(_ id: String, title: String) async throws {
        _ = try await json("/api/sessions/\(id.urlPath)", method: "PATCH", body: ["title": title])
    }

    func deleteSession(_ id: String) async throws {
        _ = try await json("/api/sessions/\(id.urlPath)", method: "DELETE")
    }

    func messages(_ id: String) async throws -> [HistoryMessage] {
        let obj = try await json("/api/sessions/\(id.urlPath)/messages?inline_images=false")
        let rows = obj["data"] as? [[String: Any]] ?? []
        return rows.compactMap { r in
            let role = r["role"] as? String ?? ""
            guard role == "user" || role == "assistant" || role == "tool" else { return nil }
            let text = Self.text(from: r["content"])
            if role == "assistant", text.isEmpty { return nil }   // pure tool-call turns
            return HistoryMessage(role: role, text: text, toolName: r["tool_name"] as? String)
        }
    }

    // MARK: Runs

    func startRun(sessionId: String, input: String) async throws -> String {
        let obj = try await json("/v1/runs", method: "POST", body: ["input": input, "session_id": sessionId])
        guard let runId = obj["run_id"] as? String else { throw APIError(status: 0, message: "No run id returned") }
        return runId
    }

    func runStatus(_ runId: String) async throws -> [String: Any] {
        try await json("/v1/runs/\(runId.urlPath)")
    }

    func stopRun(_ runId: String) async throws {
        _ = try await json("/v1/runs/\(runId.urlPath)/stop", method: "POST", body: [:])
    }

    /// Reads the pending approval with its exact identity (prompt id + execution generation).
    func pendingApproval(runId: String, fallback event: RunEvent?) async -> PendingApproval? {
        if let status = try? await runStatus(runId),
           let pending = status["pending_controls"] as? [[String: Any]],
           let p = pending.first(where: { ($0["kind"] as? String ?? "approval") == "approval" }) {
            return PendingApproval(
                runId: runId,
                requestId: (p["prompt_id"] as? String) ?? (p["request_id"] as? String),
                generation: (status["execution_generation"] as? Int) ?? (p["execution_generation"] as? Int),
                command: (p["command"] as? String) ?? "",
                description: (p["description"] as? String) ?? (p["reason"] as? String) ?? "",
                choices: (p["choices"] as? [String]) ?? ["once", "session", "deny"])
        }
        guard let e = event else { return nil }
        return PendingApproval(
            runId: runId,
            requestId: e.string("request_id") ?? e.string("prompt_id"),
            generation: e.fields["execution_generation"] as? Int,
            command: e.string("command") ?? "",
            description: e.string("description") ?? "",
            choices: (e.fields["choices"] as? [String]) ?? ["once", "session", "deny"])
    }

    func respondApproval(_ a: PendingApproval, choice: String) async throws {
        var body: [String: Any] = ["choice": choice]
        if let rid = a.requestId { body["request_id"] = rid }
        if let gen = a.generation { body["execution_generation"] = gen }
        _ = try await json("/v1/runs/\(a.runId.urlPath)/approval", method: "POST", body: body)
    }

    /// Server-Sent Events for one run. Ends after the terminal run.* event or when the server closes.
    func events(runId: String) -> AsyncThrowingStream<RunEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var req = try request("/v1/runs/\(runId.urlPath)/events")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    let (bytes, resp) = try await streamSession.bytes(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200..<300).contains(status) else { throw APIError(status: status, message: "") }
                    var dataLines: [String] = []
                    for try await line in bytes.lines {
                        if line.hasPrefix(":") { continue }                 // keepalive comment
                        if line.hasPrefix("data:") {
                            dataLines.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
                            // URLSession's line iterator drops blank separators, so emit per data line
                            // whenever it parses as a complete JSON object.
                            let payload = dataLines.joined(separator: "\n")
                            if let d = payload.data(using: .utf8),
                               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                                dataLines.removeAll()
                                let name = obj["event"] as? String ?? ""
                                continuation.yield(RunEvent(name: name, fields: obj))
                                if ["run.completed", "run.failed", "run.cancelled", "run.interrupted"].contains(name) {
                                    break
                                }
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Helpers

    static func number(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let s = v as? String { return Double(s) ?? ISO8601DateFormatter().date(from: s)?.timeIntervalSince1970 }
        return nil
    }

    static func text(from content: Any?) -> String {
        if let s = content as? String { return s }
        if let parts = content as? [[String: Any]] {
            return parts.compactMap { ($0["text"] as? String) }.joined(separator: "\n")
        }
        return ""
    }
}

extension String {
    var urlPath: String { addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? self }
}
