import SwiftUI

struct ChatItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case user
        case assistant
        case tool(name: String, state: ToolState)
        case approval(PendingApproval)
        case notice
        case error
    }
    enum ToolState: Equatable { case running, done, failed }

    let id = UUID()
    var kind: Kind
    var text: String
    var callId: String? = nil
    var started = Date()
}

@MainActor
final class ChatModel: ObservableObject {
    @Published var items: [ChatItem] = []
    @Published var running = false
    @Published var status: String?
    @Published var loadingHistory = false

    let api: HermesAPI
    var session: SessionInfo
    private var runId: String?
    private var streamTask: Task<Void, Never>?
    private var assistantIndex: Int?
    private var sawTerminal = false

    init(api: HermesAPI, session: SessionInfo) {
        self.api = api
        self.session = session
    }

    func loadHistory() async {
        guard items.isEmpty else { return }
        loadingHistory = true
        defer { loadingHistory = false }
        do {
            if let origin = Continuations.origin(of: session.id) {
                // Phone copy of a PC chat: show the PC transcript first, then this copy's turns.
                let pc = try await api.messages(origin)
                items = pc.map(Self.item) + [ChatItem(kind: .notice, text: "Continued on phone")]
                items += try await api.messages(session.id).map(Self.item)
            } else {
                items = try await api.messages(session.id).map(Self.item)
                if !session.isPhoneChat && !items.isEmpty {
                    items.append(ChatItem(kind: .notice,
                        text: "\(session.sourceLabel) chat — sending a message continues it on your phone as a copy."))
                }
            }
        } catch {
            items.append(ChatItem(kind: .error, text: error.localizedDescription))
        }
    }

    private static func item(_ m: HistoryMessage) -> ChatItem {
        switch m.role {
        case "user": return ChatItem(kind: .user, text: m.text)
        case "tool": return ChatItem(kind: .tool(name: m.toolName ?? "tool", state: .done), text: "")
        default: return ChatItem(kind: .assistant, text: m.text)
        }
    }

    func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !running else { return }
        let isFirst = !items.contains { $0.kind == .user }
        items.append(ChatItem(kind: .user, text: trimmed))
        running = true
        status = "Sending…"
        sawTerminal = false
        assistantIndex = nil
        streamTask = Task {
            do {
                // A PC chat can't take new turns over the API: continue it as a phone copy that
                // carries the PC transcript as context. The PC chat itself is never modified.
                if !session.isPhoneChat {
                    let originId = session.id
                    let copy = try await api.createSession(title: "📱 " + String(session.displayTitle.prefix(60)))
                    Continuations.set(copy.id, origin: originId)
                    session = copy
                    items.insert(ChatItem(kind: .notice, text: "Continuing on your phone as a copy — the PC chat is unchanged."),
                                 at: max(items.count - 1, 0))
                } else if isFirst && (session.title ?? "").isEmpty {
                    let title = String(trimmed.prefix(48))
                    try? await api.renameSession(session.id, title: title)
                    session.title = title
                }
                let history = try await continuationHistory()
                let id = try await api.startRun(sessionId: session.id, input: trimmed, history: history)
                runId = id
                status = "Thinking…"
                try await consume(runId: id)
                if !sawTerminal { try await pollUntilDone(runId: id) }
            } catch is CancellationError {
            } catch {
                if let id = runId, !sawTerminal, (try? await pollUntilDone(runId: id)) != nil {
                    // Stream dropped (network change) but the run finished on the PC; poll recovered it.
                } else {
                    items.append(ChatItem(kind: .error, text: error.localizedDescription))
                }
            }
            running = false
            status = nil
            runId = nil
        }
    }

    /// For a phone copy of a PC chat: PC transcript + this copy's own turns, as text-only context.
    /// Hermes doesn't store history passed with a run, so it's rebuilt and resent every turn.
    /// Capped to the most recent ~150k characters so long PC chats still fit the model's context.
    private func continuationHistory() async throws -> [[String: String]]? {
        guard let origin = Continuations.origin(of: session.id) else { return nil }
        var msgs = try await api.messages(origin)
        msgs += (try? await api.messages(session.id)) ?? []
        // Text-only context. Tool results are folded in (truncated) as assistant notes so the model
        // knows what actually ran; consecutive same-role turns are merged so roles alternate.
        var history: [[String: String]] = []
        for m in msgs {
            let role: String
            let text: String
            switch m.role {
            case "user": role = "user"; text = m.text
            case "assistant": role = "assistant"; text = m.text
            case "tool":
                role = "assistant"
                let body = m.text.count > 1500 ? String(m.text.prefix(1500)) + " …[truncated]" : m.text
                text = "[\(m.toolName ?? "tool") result]\n" + body
            default: continue
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if let last = history.last, last["role"] == role {
                history[history.count - 1]["content"] = (last["content"] ?? "") + "\n\n" + text
            } else {
                history.append(["role": role, "content": text])
            }
        }
        var total = 0
        var keepFrom = history.count
        for i in stride(from: history.count - 1, through: 0, by: -1) {
            total += history[i]["content"]?.count ?? 0
            if total > 150_000 { break }
            keepFrom = i
        }
        history = Array(history[keepFrom...])
        // Must start with a user turn.
        while let first = history.first, first["role"] != "user" { history.removeFirst() }
        return history
    }

    func stop() {
        guard let id = runId else { return }
        status = "Stopping…"
        Task { try? await api.stopRun(id) }
    }

    func answer(_ approval: PendingApproval, choice: String) {
        if let idx = items.firstIndex(where: { $0.kind == .approval(approval) }) {
            let verb = choice == "deny" ? "Denied" : choice == "once" ? "Approved once" :
                       choice == "session" ? "Approved for this chat" : "Always approved"
            items[idx] = ChatItem(kind: .notice, text: "\(verb): \(approval.command)")
        }
        status = "Working…"
        Task {
            do { try await api.respondApproval(approval, choice: choice) } catch {
                items.append(ChatItem(kind: .error, text: "Approval failed: \(error.localizedDescription)"))
            }
        }
    }

    private func consume(runId: String) async throws {
        for try await ev in api.events(runId: runId) {
            handle(ev, runId: runId)
        }
    }

    private func pollUntilDone(runId: String) async throws {
        for _ in 0..<900 {   // up to ~30 min
            let s = try await api.runStatus(runId)
            let st = s["status"] as? String ?? ""
            if st == "waiting_for_approval", !items.contains(where: { if case .approval = $0.kind { return true }; return false }) {
                if let a = await api.pendingApproval(runId: runId, fallback: nil) {
                    items.append(ChatItem(kind: .approval(a), text: ""))
                }
            }
            if ["completed", "failed", "cancelled", "interrupted"].contains(st) {
                finish(status: st, output: s["output"] as? String, error: s["error"] as? String)
                return
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func handle(_ ev: RunEvent, runId: String) {
        switch ev.name {
        case "run.queued":
            status = "Queued…"
        case "run.started", "message.started":
            status = "Thinking…"
        case "message.delta":
            if let d = ev.string("delta") { appendAssistant(d) }
            status = "Writing…"
        case "message.interim":
            if (ev.fields["already_streamed"] as? Bool) != true, let t = ev.string("text") {
                items.append(ChatItem(kind: .assistant, text: t))
                assistantIndex = nil
            }
        case "tool.started":
            let name = ev.string("tool") ?? "tool"
            items.append(ChatItem(kind: .tool(name: name, state: .running), text: ev.string("preview") ?? "",
                                  callId: ev.string("tool_call_id")))
            assistantIndex = nil
            status = "Running \(name)…"
        case "tool.completed", "tool.failed":
            let failed = ev.name == "tool.failed" || (ev.fields["error"] as? Bool) == true
            let callId = ev.string("tool_call_id")
            let name = ev.string("tool")
            if let idx = items.lastIndex(where: { item in
                guard case .tool(let n, .running) = item.kind else { return false }
                if let callId, let c = item.callId { return c == callId }
                return name == nil || n == name
            }), case .tool(let n, _) = items[idx].kind {
                items[idx].kind = .tool(name: n, state: failed ? .failed : .done)
            }
            status = "Thinking…"
        case "approval.request":
            status = "Waiting for your approval"
            Task {
                if let a = await api.pendingApproval(runId: runId, fallback: ev) {
                    items.append(ChatItem(kind: .approval(a), text: ""))
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                }
            }
        case "approval.responded":
            items.removeAll { if case .approval = $0.kind { return true }; return false }
        case "subagent.start":
            items.append(ChatItem(kind: .notice, text: "Started a sub-agent"))
        case "run.completed":
            finish(status: "completed", output: ev.string("output"), error: nil)
        case "run.failed":
            finish(status: "failed", output: ev.string("output"), error: ev.string("error"))
        case "run.cancelled", "run.interrupted":
            finish(status: "cancelled", output: nil, error: ev.string("error"))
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

    private func finish(status st: String, output: String?, error: String?) {
        sawTerminal = true
        items.removeAll { if case .approval = $0.kind { return true }; return false }
        // Any tool still marked running is done now.
        for i in items.indices { if case .tool(let n, .running) = items[i].kind { items[i].kind = .tool(name: n, state: .done) } }
        let streamed = assistantIndex.map { items[$0].text } ?? ""
        if let out = output, !out.isEmpty, streamed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(ChatItem(kind: .assistant, text: out))
        } else if let i = assistantIndex, let out = output, !out.isEmpty, out.count > streamed.count {
            items[i].text = out   // deltas can lag the final answer; trust the server's final text
        }
        switch st {
        case "failed": items.append(ChatItem(kind: .error, text: error ?? "The run failed."))
        case "cancelled", "interrupted": items.append(ChatItem(kind: .notice, text: error ?? "Stopped."))
        default: break
        }
        assistantIndex = nil
    }
}

struct ChatView: View {
    @StateObject private var model: ChatModel
    @State private var draft = ""
    @FocusState private var focused: Bool

    init(session: SessionInfo, api: HermesAPI) {
        _model = StateObject(wrappedValue: ChatModel(api: api, session: session))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if model.loadingHistory { ProgressView().frame(maxWidth: .infinity) }
                        ForEach(model.items) { item in
                            ChatRow(item: item) { approval, choice in model.answer(approval, choice: choice) }
                                .id(item.id)
                        }
                        if let s = model.status {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(s).font(.footnote).foregroundStyle(.secondary)
                            }
                            .id("status")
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
            }
            Divider()
            HStack(alignment: .bottom, spacing: 8) {
                TextField(model.session.isPhoneChat ? "Message Hermes" : "Continue on phone…", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($focused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
                if model.running {
                    Button { model.stop() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 32))
                    }
                    .tint(.red)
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
        .navigationTitle(model.session.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.loadHistory() }
    }
}

struct ChatRow: View {
    let item: ChatItem
    let onApproval: (PendingApproval, String) -> Void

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
