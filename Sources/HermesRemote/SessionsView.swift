import SwiftUI

struct SessionsView: View {
    @EnvironmentObject var state: AppState
    @State private var sessions: [SessionInfo] = []
    @State private var loading = false
    @State private var error: String?
    @State private var path: [SessionInfo] = []
    @State private var showSettings = false
    @State private var connected: Bool?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.footnote)
                    }
                }
                Section {
                    ForEach(sessions) { s in
                        NavigationLink(value: s) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(s.displayTitle).lineLimit(1).font(.body.weight(.medium))
                                if let t = s.lastActive {
                                    Text(Date(timeIntervalSince1970: t), style: .relative)
                                        .font(.caption).foregroundStyle(.secondary)
                                    + Text(" ago").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .onDelete(perform: delete)
                } header: {
                    if !sessions.isEmpty { Text("Chats") }
                }
                if sessions.isEmpty && !loading && error == nil {
                    Section {
                        Text("No chats yet. Tap ✏️ to start one.").foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Hermes")
            .navigationDestination(for: SessionInfo.self) { s in
                ChatView(session: s, api: state.api!)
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
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }

    private func load() async {
        guard let api = state.api else { return }
        loading = true
        defer { loading = false }
        do {
            sessions = try await api.listSessions()
            error = nil
            connected = true
        } catch {
            self.error = error.localizedDescription
            connected = false
        }
    }

    private func newChat() {
        guard let api = state.api else { return }
        Task {
            do {
                let s = try await api.createSession()
                sessions.insert(s, at: 0)
                path.append(s)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func delete(_ offsets: IndexSet) {
        guard let api = state.api else { return }
        let doomed = offsets.map { sessions[$0] }
        sessions.remove(atOffsets: offsets)
        Task {
            for s in doomed { try? await api.deleteSession(s.id) }
        }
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
