import SwiftUI

struct ChatItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case user
        case assistant
        case tool(name: String, state: ToolState)
        case approval(PendingApproval)
        case clarify(PendingClarify)
        case notice
        case error
    }
    enum ToolState: Equatable { case running, done, failed }

    let id = UUID()
    var kind: Kind
    var text: String
    var callId: String? = nil
}

struct PendingClarify: Equatable {
    let promptId: String
    let generation: Int?
    let question: String
    let choices: [String]
}

/// One chat screen. Every chat (desktop, terminal, phone) is opened LIVE through the gateway
/// socket — the same session Hermes Desktop shows, so a conversation continues across devices.
/// Old API-server phone chats the gateway won't resume fall back to the /v1/runs path.
@MainActor
final class ChatModel: ObservableObject {
    @Published var items: [ChatItem] = []
    @Published var running = false
    @Published var status: String?
    @Published var loadingHistory = false
    @Published var liveState: String?

    let api: HermesAPI
    let gateway: GatewaySocket?
    var session: SessionInfo

    // Live (gateway) state
    private(set) var runtimeId: String?
    private var generation: Int?
    private var revision: Int?
    /// Model / effort / fast / yolo / title / usage of the live session (session.info + usage events).
    @Published var live = LiveInfo()
    @Published var gone = false
    var isLive: Bool { runtimeId != nil }
    private var listener: UUID?
    private var reconnectListener: UUID?
    private var assistantIndex: Int?
    private var turnFromHere = false

    // Legacy /v1/runs state
    private var legacyRunId: String?
    private var sawTerminal = false

    init(api: HermesAPI, gateway: GatewaySocket?, session: SessionInfo) {
        self.api = api
        self.gateway = gateway
        self.session = session
    }

    func close() {
        if let l = listener { gateway?.remove(l) }
        if let r = reconnectListener { gateway?.remove(r) }
        listener = nil
        reconnectListener = nil
    }

    // MARK: Open

    func open() async {
        guard listener == nil else { return }
        loadingHistory = true
        await reloadHistory()
        loadingHistory = false
        await attachLive()
    }

    private func reloadHistory() async {
        do {
            var rows: [ChatItem] = []
            if let origin = Continuations.origin(of: session.id) {
                rows = try await api.messages(origin).map(Self.item) + [ChatItem(kind: .notice, text: "Continued on phone")]
            }
            rows += try await api.messages(session.id).map(Self.item)
            // Keep live cards (approvals / questions) that aren't part of the transcript.
            let cards = items.filter {
                if case .approval = $0.kind { return true }
                if case .clarify = $0.kind { return true }
                return false
            }
            items = rows + cards
            assistantIndex = nil
        } catch {
            items.append(ChatItem(kind: .error, text: error.localizedDescription))
        }
    }

    private func attachLive() async {
        guard let gateway else { return }
        listener = gateway.onEvent { [weak self] ev in self?.handleLive(ev) }
        reconnectListener = gateway.onReconnect { [weak self] in
            guard let self, self.runtimeId != nil else { return }
            Task { await self.resume(refresh: true) }
        }
        await resume(refresh: false)
    }

    private func resume(refresh: Bool) async {
        guard let gateway else { return }
        do {
            liveState = "Connecting…"
            let r = try await gateway.call("session.resume", ["session_id": session.id, "omit_messages": true], timeout: 45)
            runtimeId = r["session_id"] as? String
            generation = r["execution_generation"] as? Int
            revision = r["revision"] as? Int
            if let info = r["info"] as? [String: Any] { live.merge(info) }
            liveState = nil
            let isRunning = (r["running"] as? Bool) ?? false
            running = isRunning
            status = isRunning ? "Working on your PC…" : nil
            for p in (r["prompts"] as? [[String: Any]]) ?? [] { addPrompt(p, generation: generation) }
            if refresh { await reloadHistory() }
        } catch {
            runtimeId = nil
            if session.isPhoneChat {
                liveState = nil   // old API-server chat: the legacy path still works
            } else {
                liveState = "Live connection failed: \(error.localizedDescription)"
            }
        }
    }

    private static func item(_ m: HistoryMessage) -> ChatItem {
        switch m.role {
        case "user": return ChatItem(kind: .user, text: m.text)
        case "tool": return ChatItem(kind: .tool(name: m.toolName ?? "tool", state: .done), text: "")
        default: return ChatItem(kind: .assistant, text: m.text)
        }
    }

    // MARK: Send / stop / answer

    func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !running else { return }
        items.append(ChatItem(kind: .user, text: trimmed))
        running = true
        status = "Sending…"
        assistantIndex = nil
        if let rid = runtimeId, let gateway {
            turnFromHere = true
            Task {
                do {
                    _ = try await gateway.call("prompt.submit", [
                        "session_id": rid, "text": trimmed, "submission_id": UUID().uuidString.lowercased(),
                    ])
                    if status == "Sending…" { status = "Thinking…" }
                } catch {
                    items.append(ChatItem(kind: .error, text: "Send failed: \(error.localizedDescription)"))
                    running = false
                    status = nil
                    turnFromHere = false
                }
            }
        } else if session.isPhoneChat {
            legacySend(trimmed)
        } else {
            items.append(ChatItem(kind: .error, text: liveState ?? "Not connected to your PC."))
            running = false
            status = nil
        }
    }

    func stop() {
        status = "Stopping…"
        if let rid = runtimeId, let gateway {
            var params: [String: Any] = ["session_id": rid]
            if let g = generation { params["execution_generation"] = g }
            Task {
                do { _ = try await gateway.call("session.interrupt", params) } catch {
                    items.append(ChatItem(kind: .error, text: "Stop failed: \(error.localizedDescription)"))
                }
            }
        } else if let id = legacyRunId {
            Task { try? await api.stopRun(id) }
        }
    }

    func answer(_ approval: PendingApproval, choice: String) {
        replaceCard(where: { if case .approval(let a) = $0.kind { return a == approval }; return false },
                    with: "\(Self.verb(choice)): \(approval.command)")
        status = "Working…"
        Task {
            do {
                if let rid = runtimeId, let gateway, let pid = approval.requestId {
                    _ = try await gateway.call("approval.respond", [
                        "session_id": rid, "prompt_id": pid, "choice": choice,
                        "execution_generation": approval.generation ?? generation ?? 0,
                    ])
                } else {
                    try await api.respondApproval(approval, choice: choice)
                }
            } catch {
                items.append(ChatItem(kind: .error, text: "Approval failed: \(error.localizedDescription)"))
            }
        }
    }

    func answer(_ q: PendingClarify, with text: String) {
        replaceCard(where: { if case .clarify(let c) = $0.kind { return c == q }; return false },
                    with: "Answered: \(text.isEmpty ? "(skipped)" : text)")
        guard let rid = runtimeId, let gateway else { return }
        Task {
            do {
                _ = try await gateway.call("clarify.respond", [
                    "session_id": rid, "prompt_id": q.promptId, "answer": text,
                    "execution_generation": q.generation ?? generation ?? 0,
                ])
            } catch {
                items.append(ChatItem(kind: .error, text: "Answer failed: \(error.localizedDescription)"))
            }
        }
    }

    private static func verb(_ choice: String) -> String {
        switch choice {
        case "deny": return "Denied"
        case "once": return "Approved once"
        case "session": return "Approved for this chat"
        default: return "Always approved"
        }
    }

    private func replaceCard(where match: (ChatItem) -> Bool, with notice: String) {
        if let idx = items.firstIndex(where: match) {
            items[idx] = ChatItem(kind: .notice, text: notice)
        }
    }

    // MARK: Live events

    private func addPrompt(_ p: [String: Any], generation gen: Int?) {
        guard let pid = (p["prompt_id"] as? String) ?? (p["request_id"] as? String) else { return }
        let kind = (p["kind"] as? String) ?? (p["question"] != nil ? "clarify" : "approval")
        let exists = items.contains { item in
            switch item.kind {
            case .approval(let a): return a.requestId == pid
            case .clarify(let c): return c.promptId == pid
            default: return false
            }
        }
        guard !exists else { return }
        if kind == "clarify" {
            items.append(ChatItem(kind: .clarify(PendingClarify(
                promptId: pid, generation: (p["execution_generation"] as? Int) ?? gen,
                question: (p["question"] as? String) ?? "Hermes has a question",
                choices: (p["choices"] as? [String]) ?? [])), text: ""))
        } else {
            items.append(ChatItem(kind: .approval(PendingApproval(
                runId: "", requestId: pid, generation: (p["execution_generation"] as? Int) ?? gen,
                command: (p["command"] as? String) ?? "", description: (p["description"] as? String) ?? "",
                choices: (p["choices"] as? [String]) ?? ["once", "session", "deny"])), text: ""))
        }
        status = "Waiting for you"
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    private func handleLive(_ ev: GatewayEvent) {
        guard let rid = runtimeId, ev.sessionId == rid else { return }
        if let g = ev.generation { generation = g }
        switch ev.type {
        case "session.info":
            live.merge(ev.payload)
        case "session.usage":
            live.mergeUsage(ev.payload)
        case "message.start":
            running = true
            if status == nil || status == "Sending…" { status = "Thinking…" }
            if !turnFromHere {
                // A turn started from the PC: pull its user message in.
                Task {
                    await reloadHistory()
                    running = true
                    status = "Working on your PC…"
                }
            }
        case "thinking.delta":
            if let t = ev.string("text"), !t.isEmpty { status = t }
        case "message.delta":
            if let d = ev.string("text"), !d.isEmpty {
                appendAssistant(d)
                status = "Writing…"
            }
        case "tool.start":
            let name = ev.string("name") ?? ev.string("tool_name") ?? "tool"
            items.append(ChatItem(kind: .tool(name: name, state: .running), text: ev.string("context") ?? "",
                                  callId: ev.string("tool_id") ?? ev.string("tool_call_id")))
            assistantIndex = nil
            status = "Running \(name)…"
        case "tool.complete":
            let callId = ev.string("tool_id") ?? ev.string("tool_call_id")
            let failed = (ev.payload["is_error"] as? Bool) == true
            if let idx = items.lastIndex(where: { item in
                guard case .tool(_, .running) = item.kind else { return false }
                return callId == nil || item.callId == callId
            }), case .tool(let n, _) = items[idx].kind {
                items[idx].kind = .tool(name: n, state: failed ? .failed : .done)
            }
            status = "Thinking…"
        case "approval.request", "clarify.request":
            var p = ev.payload
            p["kind"] = ev.type == "clarify.request" ? "clarify" : "approval"
            addPrompt(p, generation: ev.generation)
        case let t where t.hasSuffix(".settled"):
            if let pid = ev.string("prompt_id") {
                items.removeAll { item in
                    switch item.kind {
                    case .approval(let a): return a.requestId == pid
                    case .clarify(let c): return c.promptId == pid
                    default: return false
                    }
                }
            }
        case "subagent.start":
            items.append(ChatItem(kind: .notice, text: "Started a sub-agent"))
        case "error":
            if let m = ev.string("message") ?? ev.string("text") { items.append(ChatItem(kind: .error, text: m)) }
        case "message.complete":
            let outcome = ev.string("outcome") ?? ev.string("status") ?? ""
            for i in items.indices {
                if case .tool(let n, .running) = items[i].kind { items[i].kind = .tool(name: n, state: .done) }
            }
            if let final = ev.string("text"), !final.isEmpty {
                if let i = assistantIndex, i < items.count { items[i].text = final } else {
                    items.append(ChatItem(kind: .assistant, text: final))
                }
            }
            if outcome == "cancelled" || outcome == "interrupted" { items.append(ChatItem(kind: .notice, text: "Stopped.")) }
            if outcome == "failed", let e = ev.string("error") { items.append(ChatItem(kind: .error, text: e)) }
            running = false
            status = nil
            assistantIndex = nil
            turnFromHere = false
            // Settle onto the stored transcript (also picks up anything typed on the PC).
            Task { await reloadHistory() }
        default:
            break
        }
    }

    private func appendAssistant(_ delta: String) {
        if let i = assistantIndex, i < items.count, items[i].kind == .assistant {
            items[i].text += delta
        } else {
            items.append(ChatItem(kind: .assistant, text: delta))
            assistantIndex = items.count - 1
        }
    }

    // MARK: Settings & chat actions (live chats only)

    private func requireLive() throws -> (String, GatewaySocket) {
        guard let rid = runtimeId, let gateway else {
            throw GatewayError(code: 0, message: "This chat isn't connected live.")
        }
        return (rid, gateway)
    }

    /// Revision-fenced `session.mutate`, retried once at the fresh fences if another device moved the chat.
    @discardableResult
    func mutate(_ op: String, _ payload: [String: Any]) async throws -> [String: Any] {
        let (rid, gateway) = try requireLive()
        func attempt() async throws -> [String: Any] {
            try await gateway.call("session.mutate", [
                "session_id": rid, "request_id": UUID().uuidString.lowercased(),
                "expected_revision": revision ?? 0, "expected_generation": generation ?? 0,
                "operation": op, "payload": payload,
            ], timeout: op == "compress" ? 180 : 45)
        }
        var out: [String: Any]
        do {
            out = try await attempt()
        } catch let e as GatewayError where e.reason == "revision_conflict" || e.reason == "stale_generation" {
            if let r = e.data["revision"] as? Int { revision = r }
            if let g = e.data["execution_generation"] as? Int { generation = g }
            out = try await attempt()
        }
        if let r = out["revision"] as? Int { revision = r }
        if let g = out["execution_generation"] as? Int { generation = g }
        return out
    }

    enum PickResult { case applied, deferred, needsConfirm(message: String, token: String) }

    func setModel(_ model: String, provider: String, confirm: String? = nil) async throws -> PickResult {
        var payload: [String: Any] = ["model": model, "provider": provider]
        if let confirm { payload["confirm"] = confirm }
        let out = try await mutate("model", payload)
        if (out["status"] as? String) == "confirmation_required" {
            return .needsConfirm(message: (out["confirm_message"] as? String) ?? "This model is expensive. Use it anyway?",
                                 token: (out["confirm"] as? String) ?? "")
        }
        live.model = (out["model"] as? String) ?? model
        live.provider = (out["provider"] as? String) ?? provider
        if let eff = out["effort"] as? String { live.effort = eff }
        return (out["status"] as? String) == "deferred" ? .deferred : .applied
    }

    func setEffort(_ level: String) async throws -> PickResult {
        let out = try await mutate("reasoning", ["effort": level])
        live.effort = (out["effort"] as? String) ?? level
        return (out["status"] as? String) == "deferred" ? .deferred : .applied
    }

    private func configSet(_ key: String, _ value: String, session: Bool = true) async throws -> [String: Any] {
        let (rid, gateway) = try requireLive()
        var params: [String: Any] = ["key": key, "value": value]
        if session { params["session_id"] = rid }
        return try await gateway.call("config.set", params)
    }

    func setFast(_ on: Bool) async throws {
        let out = try await configSet("fast", on ? "fast" : "normal")
        live.fast = (out["value"] as? String).map { $0 != "normal" } ?? on
    }

    func setYolo(_ on: Bool) async throws {
        let out = try await configSet("yolo", on ? "on" : "off")
        live.yolo = (out["value"] as? String).map { $0 == "1" || $0 == "on" || $0 == "true" } ?? on
    }

    func approvalsMode() async -> String? {
        guard let gateway else { return nil }
        return (try? await gateway.call("config.get", ["key": "approvals.mode"]))?["value"] as? String
    }

    func setApprovalsMode(_ mode: String) async throws -> String {
        let out = try await configSet("approvals.mode", mode, session: false)
        return (out["value"] as? String) ?? mode
    }

    func setPersonality(_ name: String) async throws {
        _ = try await configSet("personality", name, session: false)
        live.personality = name
    }

    func modelOptions() async throws -> [ProviderOption] {
        let (rid, gateway) = try requireLive()
        let out = try await gateway.call("model.options", ["session_id": rid], timeout: 45)
        return ((out["providers"] as? [[String: Any]]) ?? []).compactMap(ProviderOption.init)
    }

    func rename(_ title: String) async throws {
        let out = try await mutate("rename", ["title": title])
        live.title = (out["title"] as? String) ?? title
        session.title = live.title
    }

    func compress() async throws -> String {
        status = "Compressing…"
        defer { status = nil }
        let out = try await mutate("compress", [:])
        if (out["status"] as? String) == "noop" { return "Nothing to compress yet: this chat is still short." }
        await reloadHistory()
        if let b = out["before_tokens"] as? Int, let a = out["after_tokens"] as? Int {
            return "Compressed: \(b.formatted()) → \(a.formatted()) tokens"
        }
        return (out["message"] as? String) ?? "Compressed."
    }

    /// New chat that shares this chat's history so far. Returns the child's stored id.
    func branch() async throws -> String {
        let out = try await mutate("branch", [:])
        guard let child = (out["branched_session_id"] as? String) ?? (out["session_id"] as? String) else {
            throw GatewayError(code: 0, message: "No branch id returned")
        }
        return child
    }

    func archive() async throws {
        try await mutate("archive", ["archived": true])
        gone = true
    }

    func delete() async throws {
        try await mutate("delete", [:])
        gone = true
    }

    /// Nudge the running turn without stopping it (lands in the next tool result).
    func steer(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let rid = runtimeId, let gateway else { return }
        items.append(ChatItem(kind: .notice, text: "Steer: \(trimmed)"))
        Task {
            do {
                let out = try await gateway.call("session.steer", [
                    "session_id": rid, "text": trimmed, "execution_generation": generation ?? 0,
                ])
                if (out["status"] as? String) == "rejected" {
                    items.append(ChatItem(kind: .error, text: "Steer wasn't delivered (the turn had already finished)."))
                }
            } catch {
                items.append(ChatItem(kind: .error, text: "Steer failed: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: Legacy /v1/runs path (old API-server phone chats only)

    private func legacySend(_ text: String) {
        sawTerminal = false
        Task {
            do {
                let history = try await continuationHistory()
                let id = try await api.startRun(sessionId: session.id, input: text, history: history)
                legacyRunId = id
                status = "Thinking…"
                for try await ev in api.events(runId: id) { handleLegacy(ev, runId: id) }
                if !sawTerminal { await reloadHistory() }
            } catch {
                items.append(ChatItem(kind: .error, text: error.localizedDescription))
            }
            running = false
            status = nil
            legacyRunId = nil
        }
    }

    private func handleLegacy(_ ev: RunEvent, runId: String) {
        switch ev.name {
        case "message.delta":
            if let d = ev.string("delta") { appendAssistant(d) }
        case "tool.started":
            items.append(ChatItem(kind: .tool(name: ev.string("tool") ?? "tool", state: .running),
                                  text: ev.string("preview") ?? "", callId: ev.string("tool_call_id")))
            assistantIndex = nil
        case "tool.completed", "tool.failed":
            if let idx = items.lastIndex(where: { if case .tool(_, .running) = $0.kind { return true }; return false }),
               case .tool(let n, _) = items[idx].kind {
                items[idx].kind = .tool(name: n, state: ev.name == "tool.failed" ? .failed : .done)
            }
        case "approval.request":
            Task {
                if let a = await api.pendingApproval(runId: runId, fallback: ev) {
                    items.append(ChatItem(kind: .approval(a), text: ""))
                }
            }
        case "run.completed", "run.failed", "run.cancelled", "run.interrupted":
            sawTerminal = true
            if let out = ev.string("output"), !out.isEmpty, assistantIndex == nil {
                items.append(ChatItem(kind: .assistant, text: out))
            }
            if ev.name != "run.completed" { items.append(ChatItem(kind: .notice, text: ev.string("error") ?? "Stopped.")) }
            assistantIndex = nil
        default: break
        }
    }

    private func continuationHistory() async throws -> [[String: String]]? {
        guard let origin = Continuations.origin(of: session.id) else { return nil }
        let msgs = try await api.messages(origin) + ((try? await api.messages(session.id)) ?? [])
        var history: [[String: String]] = []
        for m in msgs {
            let role: String, text: String
            switch m.role {
            case "user": role = "user"; text = m.text
            case "assistant": role = "assistant"; text = m.text
            case "tool": role = "assistant"; text = "[\(m.toolName ?? "tool") result]\n" + String(m.text.prefix(1500))
            default: continue
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if let last = history.last, last["role"] == role {
                history[history.count - 1]["content"] = (last["content"] ?? "") + "\n\n" + text
            } else { history.append(["role": role, "content": text]) }
        }
        var total = 0, keep = history.count
        for i in stride(from: history.count - 1, through: 0, by: -1) {
            total += history[i]["content"]?.count ?? 0
            if total > 150_000 { break }
            keep = i
        }
        history = Array(history[keep...])
        while let f = history.first, f["role"] != "user" { history.removeFirst() }
        return history
    }
}

struct ChatView: View {
    @StateObject private var model: ChatModel
    @State private var draft = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var showSettings = false
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var confirmDelete = false
    @State private var actionNote: String?
    private let openChat: ((String) -> Void)?

    init(session: SessionInfo, api: HermesAPI, gateway: GatewaySocket?, openChat: ((String) -> Void)? = nil) {
        _model = StateObject(wrappedValue: ChatModel(api: api, gateway: gateway, session: session))
        self.openChat = openChat
    }

    private var steering: Bool { model.running && model.isLive }

    private func act(_ op: @escaping () async throws -> String?) {
        Task {
            do { actionNote = try await op() } catch { actionNote = error.localizedDescription }
        }
    }

    var body: some View { decorate(mainContent) }

    private var mainContent: some View {
        VStack(spacing: 0) {
            if let s = model.liveState {
                Text(s).font(.caption).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity).padding(6).background(Color.orange.opacity(0.1))
            }
            if let n = actionNote {
                Text(n).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(6).background(Theme.card)
                    .onTapGesture { actionNote = nil }
                    .task(id: n) { try? await Task.sleep(nanoseconds: 4_000_000_000); if actionNote == n { actionNote = nil } }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if model.loadingHistory { ProgressView().frame(maxWidth: .infinity) }
                        ForEach(model.items) { item in
                            ChatRow(item: item,
                                    onApproval: { a, c in model.answer(a, choice: c) },
                                    onClarify: { q, t in model.answer(q, with: t) })
                                .id(item.id)
                        }
                        if let s = model.status {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(s).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .padding(.leading, 4)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: model.items) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: model.status) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: model.loadingHistory) { _, loading in if !loading { proxy.scrollTo("bottom", anchor: .bottom) } }
            }
            Divider()
            HStack(alignment: .bottom, spacing: 8) {
                TextField(steering ? "Steer Hermes (doesn't stop it)" : "Message Hermes", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($focused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
                if model.running {
                    if steering && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            model.steer(draft)
                            draft = ""
                        } label: {
                            Image(systemName: "arrow.uturn.right.circle.fill").font(.system(size: 32))
                        }
                        .tint(Theme.accent)
                    } else {
                        Button { model.stop() } label: {
                            Image(systemName: "stop.circle.fill").font(.system(size: 32))
                        }
                        .tint(.red)
                    }
                } else {
                    Button {
                        model.send(draft)
                        draft = ""
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 32))
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    @ToolbarContentBuilder
    private var chatToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Button { if model.isLive { showSettings = true } } label: {
                VStack(spacing: 0) {
                    Text(model.live.title ?? model.session.displayTitle).font(.headline).lineLimit(1)
                    if model.isLive && !model.live.chip.isEmpty {
                        HStack(spacing: 3) {
                            Text(model.live.chip)
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                        }
                        .font(.caption2)
                        .foregroundStyle(model.live.yolo ? .red : .secondary)
                        .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        ToolbarItem(placement: .topBarTrailing) {
            chatMenu
        }
    }

    private var chatMenu: some View {
        Menu {
            Button { showSettings = true } label: { Label("Model & settings", systemImage: "slider.horizontal.3") }
            Button {
                newTitle = model.live.title ?? model.session.title ?? ""
                renaming = true
            } label: { Label("Rename", systemImage: "pencil") }
            Button {
                act { try await model.compress() }
            } label: { Label("Compress context", systemImage: "arrow.down.right.and.arrow.up.left") }
            .disabled(model.running)
            Button {
                act {
                    let child = try await model.branch()
                    openChat?(child)
                    return "Branched into a new chat"
                }
            } label: { Label("Branch into new chat", systemImage: "arrow.triangle.branch") }
            .disabled(model.running)
            Divider()
            Button {
                act { try await model.archive(); return nil }
            } label: { Label("Archive", systemImage: "archivebox") }
            Button(role: .destructive) { confirmDelete = true } label: { Label("Delete chat", systemImage: "trash") }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .disabled(!model.isLive)
    }

    private func decorate<V: View>(_ content: V) -> some View {
        content
            .navigationTitle(model.live.title ?? model.session.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { chatToolbar }
            .sheet(isPresented: $showSettings) { ChatSettingsView(model: model) }
            .alert("Rename chat", isPresented: $renaming) {
                TextField("Title", text: $newTitle)
                Button("Save") {
                    let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { act { try await model.rename(t); return "Renamed" } }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete this chat on all devices?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { act { try await model.delete(); return nil } }
            }
            .onChange(of: model.gone) { _, gone in if gone { dismiss() } }
            .task { await model.open() }
            .onDisappear { model.close() }
    }
}

struct ChatRow: View {
    let item: ChatItem
    let onApproval: (PendingApproval, String) -> Void
    let onClarify: (PendingClarify, String) -> Void
    @State private var clarifyText = ""

    var body: some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(item.text)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(Theme.bubbleUser, in: RoundedRectangle(cornerRadius: 14))
            }
        case .assistant:
            Text(markdown(item.text))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
        case .tool(let name, let state):
            HStack(alignment: .top, spacing: 8) {
                Group {
                    switch state {
                    case .running: ProgressView().controlSize(.mini)
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                    }
                }
                .font(.caption)
                .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.caption.monospaced().weight(.semibold))
                    if !item.text.isEmpty {
                        Text(item.text).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
        case .approval(let a):
            VStack(alignment: .leading, spacing: 10) {
                Label("Hermes wants to run", systemImage: "exclamationmark.shield.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(.orange)
                if !a.command.isEmpty {
                    Text(a.command)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                }
                if !a.description.isEmpty {
                    Text(a.description).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Approve") { onApproval(a, "once") }.buttonStyle(.borderedProminent)
                    if a.choices.contains("session") {
                        Button("For this chat") { onApproval(a, "session") }.buttonStyle(.bordered)
                    }
                    Spacer()
                    Button("Deny", role: .destructive) { onApproval(a, "deny") }.buttonStyle(.bordered)
                }
                .font(.footnote)
            }
            .padding(12)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        case .clarify(let q):
            VStack(alignment: .leading, spacing: 10) {
                Label("Hermes asks", systemImage: "questionmark.bubble.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(Theme.accent)
                Text(q.question).font(.callout)
                ForEach(q.choices, id: \.self) { c in
                    Button(c) { onClarify(q, c) }.buttonStyle(.bordered).font(.footnote)
                }
                HStack {
                    TextField("Your answer", text: $clarifyText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                    Button("Send") { onClarify(q, clarifyText) }
                        .buttonStyle(.borderedProminent)
                        .disabled(clarifyText.isEmpty)
                }
                .font(.footnote)
            }
            .padding(12)
            .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        case .notice:
            Text(item.text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .center)
        case .error:
            Label(item.text, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}
