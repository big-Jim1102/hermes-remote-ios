import SwiftUI

enum ChatFilter: String, CaseIterable, Identifiable {
    case all = "All", desktop = "Desktop", phone = "Phone", other = "Other"
    var id: String { rawValue }

    func matches(_ s: SessionInfo) -> Bool {
        switch self {
        case .all: return true
        case .desktop: return s.source == "local"
        case .phone: return s.isPhoneChat
        case .other: return s.source != "local" && !s.isPhoneChat
        }
    }
}

struct SessionsView: View {
    @EnvironmentObject var state: AppState
    @State private var sessions: [SessionInfo] = []
    @State private var loading = false
    @State private var hasMore = false
    @State private var error: String?
    @State private var path: [SessionInfo] = []
    @State private var showSettings = false
    @State private var connected: Bool?
    @State private var filter: ChatFilter = .all
    @State private var search = ""

    private var shown: [SessionInfo] {
        sessions.filter { s in
            filter.matches(s) && (search.isEmpty || s.displayTitle.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    Picker("Show", selection: $filter) {
                        ForEach(ChatFilter.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.footnote)
                    }
                }
                Section {
                    ForEach(shown) { s in
                        NavigationLink(value: s) { SessionRow(session: s) }
                            .deleteDisabled(!s.isPhoneChat)   // never delete PC chats from the phone
                    }
                    .onDelete(perform: delete)
                    if hasMore && search.isEmpty {
                        Button {
                            Task { await load(more: true) }
                        } label: {
                            HStack { Spacer(); if loading { ProgressView() } else { Text("Load older chats") }; Spacer() }
                        }
                    }
                }
                if shown.isEmpty && !loading && error == nil {
                    Section {
                        Text(sessions.isEmpty ? "No chats yet. Tap ✏️ to start one." : "No chats match.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .searchable(text: $search, prompt: "Search chats")
            .navigationTitle("Hermes")
            .navigationDestination(for: SessionInfo.self) { s in
                ChatView(session: s, api: state.api!, gateway: state.gateway) { childId in
                    let child = SessionInfo(id: childId, title: nil, preview: nil,
                                            lastActive: Date().timeIntervalSince1970, messageCount: nil, source: "local")
                    sessions.insert(child, at: 0)
                    path.append(child)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(connected == true ? .green : connected == false ? .red : .gray)
                                .frame(width: 8, height: 8)
                            Image(systemName: "gearshape")
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { newChat() } label: { Image(systemName: "square.and.pencil") }
                }
            }
            .refreshable { await load() }
            .overlay { if loading && sessions.isEmpty { ProgressView() } }
            .task { await load() }
            .onAppear { if !sessions.isEmpty { Task { await load() } } }   // refresh when coming back from a chat
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }

    private func load(more: Bool = false) async {
        guard let api = state.api, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await api.listSessions(offset: more ? sessions.count : 0)
            if more {
                let known = Set(sessions.map(\.id))
                sessions += page.sessions.filter { !known.contains($0.id) }
            } else {
                sessions = page.sessions
            }
            hasMore = page.hasMore
            error = nil
            connected = true
        } catch {
            self.error = error.localizedDescription
            connected = false
        }
    }

    /// New chats are created live on the gateway (like Hermes Desktop does), so they show up in
    /// the Desktop sidebar and can be continued there.
    private func newChat() {
        guard let gateway = state.gateway else { return }
        Task {
            do {
                let r = try await gateway.call("session.create", [
                    "request_id": UUID().uuidString.lowercased(), "source": "gui",
                ], timeout: 45)
                guard let id = (r["stored_session_id"] as? String) ?? (r["session_id"] as? String) else {
                    throw GatewayError(code: 0, message: "No session id returned")
                }
                let s = SessionInfo(id: id, title: nil, preview: nil, lastActive: Date().timeIntervalSince1970,
                                    messageCount: 0, source: "local")
                sessions.insert(s, at: 0)
                path.append(s)
            } catch {
                self.error = "Couldn't start a chat: \(error.localizedDescription)"
            }
        }
    }

    private func delete(_ offsets: IndexSet) {
        guard let api = state.api else { return }
        let doomed = offsets.map { shown[$0] }.filter(\.isPhoneChat)
        sessions.removeAll { s in doomed.contains { $0.id == s.id } }
        Task {
            for s in doomed {
                try? await api.deleteSession(s.id)
                Continuations.remove(s.id)
            }
        }
    }
}

struct SessionRow: View {
    let session: SessionInfo

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: session.sourceIcon)
                .font(.footnote)
                .foregroundStyle(session.isPhoneChat ? Theme.accent : .secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(session.displayTitle).lineLimit(1).font(.body.weight(.medium))
                HStack(spacing: 4) {
                    Text(session.sourceLabel)
                    if let t = session.lastActive {
                        Text("·")
                        Text(Date(timeIntervalSince1970: t), style: .relative)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var status = "Checking…"
    @State private var confirmUnpair = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    LabeledContent("Address", value: state.creds?.url ?? "-")
                    LabeledContent("Status", value: status)
                }
                Section("Security") {
                    Label("App lock: Face ID / Touch ID / passcode", systemImage: "faceid")
                    Label("Device token: Cloudflare Access", systemImage: "key.horizontal")
                    Label("Hermes API key", systemImage: "lock")
                    Label("Stored in Keychain (this device only)", systemImage: "iphone")
                }
                .font(.footnote)
                Section {
                    Button("Lock now") { state.lock(); dismiss() }
                    Button("Unpair this iPhone", role: .destructive) { confirmUnpair = true }
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                guard let api = state.api else { return }
                do {
                    let model = try await api.checkConnection()
                    status = "Connected (\(model))"
                } catch {
                    status = error.localizedDescription
                }
            }
            .confirmationDialog("Remove the keys from this iPhone?", isPresented: $confirmUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { state.unpair(); dismiss() }
            }
        }
    }
}
