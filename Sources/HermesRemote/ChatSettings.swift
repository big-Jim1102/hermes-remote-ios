import SwiftUI

/// What the live session reports about itself (`session.resume` info, `session.info` / `session.usage` events).
struct LiveInfo: Equatable {
    var model = ""
    var provider = ""
    var effort = ""
    var fast = false
    var yolo = false
    var title: String?
    var personality: String?
    var usage = Usage()

    struct Usage: Equatable {
        var input = 0, output = 0, reasoning = 0, total = 0, calls = 0
        var contextUsed: Int?, contextMax: Int?, contextPercent: Int?
        var cacheHitPct: Int?, compressions: Int?
        var costUSD: Double?
    }

    mutating func merge(_ p: [String: Any]) {
        if let v = p["model"] as? String, !v.isEmpty { model = v }
        if let v = p["provider"] as? String, !v.isEmpty { provider = v }
        if let v = p["reasoning_effort"] as? String { effort = v }
        if let v = p["fast"] as? Bool { fast = v }
        if let v = p["yolo"] as? Bool { yolo = v }
        if let v = p["title"] as? String, !v.isEmpty { title = v }
        if let v = p["personality"] as? String { personality = v.isEmpty ? "none" : v }
        if let u = p["usage"] as? [String: Any] { mergeUsage(u) }
    }

    mutating func mergeUsage(_ u: [String: Any]) {
        func int(_ k: String) -> Int? { (u[k] as? Int) ?? (u[k] as? Double).map { Int($0) } }
        if let v = int("input") { usage.input = v }
        if let v = int("output") { usage.output = v }
        if let v = int("reasoning") { usage.reasoning = v }
        if let v = int("total") { usage.total = v }
        if let v = int("calls") { usage.calls = v }
        if let v = int("context_used") { usage.contextUsed = v }
        if let v = int("context_max") { usage.contextMax = v }
        if let v = int("context_percent") { usage.contextPercent = v }
        if let v = int("cache_hit_pct") { usage.cacheHitPct = v }
        if let v = int("compressions") { usage.compressions = v }
        if let v = u["cost_usd"] as? Double { usage.costUSD = v }
    }

    /// Short label for the chat header, e.g. "claude-opus-5-5 · high".
    var chip: String {
        var parts: [String] = []
        if !model.isEmpty { parts.append(model) }
        if !effort.isEmpty { parts.append(effort) }
        if fast { parts.append("fast") }
        if yolo { parts.append("YOLO") }
        return parts.joined(separator: " · ")
    }
}

struct ModelCaps { var fast = false, reasoning = true, canDisableReasoning = true }

struct ProviderOption: Identifiable {
    let slug: String
    let name: String
    let isCurrent: Bool
    let models: [String]
    let featured: [String]
    let caps: [String: ModelCaps]
    var id: String { slug }

    init?(_ d: [String: Any]) {
        guard let slug = d["slug"] as? String, (d["authenticated"] as? Bool) ?? true else { return nil }
        self.slug = slug
        name = (d["name"] as? String) ?? slug
        isCurrent = (d["is_current"] as? Bool) ?? false
        models = (d["models"] as? [String]) ?? []
        featured = ((d["featured_models"] as? [String]) ?? []).filter { (d["models"] as? [String] ?? []).contains($0) }
        var c: [String: ModelCaps] = [:]
        for (m, v) in (d["capabilities"] as? [String: [String: Any]]) ?? [:] {
            c[m] = ModelCaps(fast: (v["fast"] as? Bool) ?? false, reasoning: (v["reasoning"] as? Bool) ?? true,
                             canDisableReasoning: (v["can_disable_reasoning"] as? Bool) ?? true)
        }
        caps = c
        if models.isEmpty { return nil }
    }
}

enum Effort {
    static let levels = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
    static func label(_ l: String) -> String {
        switch l {
        case "none": return "Off"
        case "xhigh": return "Extra high"
        default: return l.capitalized
        }
    }
}

enum Personalities {
    /// Hermes' built-in set (hermes_cli/personality.py). The gateway can switch them but not list them.
    static let builtIn = ["none", "helpful", "concise", "technical", "creative", "teacher", "kawaii", "catgirl",
                          "pirate", "shakespeare", "surfer", "noir", "uwu", "philosopher", "hype"]
}

// MARK: - Chat settings sheet

struct ChatSettingsView: View {
    @ObservedObject var model: ChatModel
    @Environment(\.dismiss) private var dismiss
    @State private var providers: [ProviderOption] = []
    @State private var loadingModels = false
    @State private var approvals: String?
    @State private var busy = false
    @State private var message: String?
    @State private var errorText: String?
    @State private var confirm: (message: String, token: String, model: String, provider: String)?

    private var caps: ModelCaps {
        providers.first { $0.slug == model.live.provider }?.caps[model.live.model] ?? ModelCaps()
    }

    var body: some View {
        NavigationStack {
            Form {
                if let m = message {
                    Section { Label(m, systemImage: "checkmark.circle").font(.footnote).foregroundStyle(.green) }
                }
                if let e = errorText {
                    Section { Label(e, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange) }
                }

                Section {
                    NavigationLink {
                        ModelPickerView(providers: providers, loading: loadingModels,
                                        current: (model.live.provider, model.live.model)) { provider, name in
                            Task { await pickModel(name, provider: provider) }
                        }
                    } label: {
                        LabeledContent("Model") {
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(model.live.model.isEmpty ? "-" : model.live.model).lineLimit(1)
                                Text(providerName(model.live.provider)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if caps.reasoning {
                        Picker("Thinking effort", selection: Binding(
                            get: { model.live.effort.isEmpty ? "medium" : model.live.effort },
                            set: { v in Task { await pickEffort(v) } })) {
                            ForEach(Effort.levels.filter { $0 != "none" || caps.canDisableReasoning }, id: \.self) {
                                Text(Effort.label($0)).tag($0)
                            }
                        }
                    }
                    if caps.fast || model.live.fast {
                        Toggle("Fast mode", isOn: Binding(get: { model.live.fast },
                                                          set: { v in run { try await model.setFast(v) } }))
                    }
                } header: { Text("This chat") } footer: {
                    Text("Changes apply to this chat on every device. Picked while Hermes is replying, they start with your next message.")
                }

                Section {
                    Toggle(isOn: Binding(get: { model.live.yolo }, set: { v in run { try await model.setYolo(v) } })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("YOLO for this chat")
                            Text("Run commands without asking").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tint(.red)
                    Picker("Approvals (all chats)", selection: Binding(
                        get: { approvals ?? "smart" },
                        set: { v in run { approvals = try await model.setApprovalsMode(v) } })) {
                        Text("Manual: always ask").tag("manual")
                        Text("Smart: ask for risky ones").tag("smart")
                        Text("Off: never ask").tag("off")
                    }
                    .disabled(approvals == nil)
                } header: { Text("Approvals") }

                Section {
                    Picker("Personality", selection: Binding(
                        get: { model.live.personality ?? "" },
                        set: { v in run { try await model.setPersonality(v) } })) {
                        if model.live.personality == nil { Text("Unchanged").tag("") }
                        ForEach(Personalities.builtIn, id: \.self) { Text($0 == "none" ? "None" : $0.capitalized).tag($0) }
                    }
                } header: { Text("Personality") } footer: { Text("Applies to all chats on your PC.") }

                Section("Usage") { UsageRows(usage: model.live.usage) }
            }
            .navigationTitle("Chat settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) { if busy { ProgressView() } }
            }
            .task { await load() }
            .alert("Expensive model", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
                Button("Use it") {
                    if let c = confirm { Task { await pickModel(c.model, provider: c.provider, token: c.token) } }
                }
                Button("Cancel", role: .cancel) { confirm = nil }
            } message: { Text(confirm?.message ?? "") }
        }
    }

    private func providerName(_ slug: String) -> String {
        providers.first { $0.slug == slug }?.name ?? slug
    }

    private func load() async {
        loadingModels = true
        async let a = model.approvalsMode()
        do { providers = try await model.modelOptions() } catch { errorText = error.localizedDescription }
        approvals = await a
        loadingModels = false
    }

    private func run(_ op: @escaping () async throws -> Void) {
        Task {
            busy = true
            errorText = nil
            message = nil
            do { try await op(); message = "Saved" } catch { errorText = error.localizedDescription }
            busy = false
        }
    }

    private func pickModel(_ name: String, provider: String, token: String? = nil) async {
        busy = true
        errorText = nil
        message = nil
        defer { busy = false }
        do {
            switch try await model.setModel(name, provider: provider, confirm: token) {
            case .applied: message = "Now using \(name)"
            case .deferred: message = "\(name) starts with your next message"
            case .needsConfirm(let m, let t): confirm = (m, t, name, provider)
            }
        } catch { errorText = error.localizedDescription }
    }

    private func pickEffort(_ level: String) async {
        busy = true
        errorText = nil
        message = nil
        defer { busy = false }
        do {
            switch try await model.setEffort(level) {
            case .deferred: message = "Effort \(Effort.label(level)) starts with your next message"
            default: message = "Thinking effort: \(Effort.label(level))"
            }
        } catch { errorText = error.localizedDescription }
    }
}

struct UsageRows: View {
    let usage: LiveInfo.Usage

    var body: some View {
        if let pct = usage.contextPercent, let used = usage.contextUsed, let max = usage.contextMax {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Context")
                    Spacer()
                    Text("\(short(used)) / \(short(max)) (\(pct)%)").foregroundStyle(.secondary).monospacedDigit()
                }
                ProgressView(value: Double(min(pct, 100)), total: 100)
                    .tint(pct > 80 ? .red : pct > 60 ? .orange : Theme.accent)
            }
        } else {
            LabeledContent("Context", value: "after the first reply")
        }
        LabeledContent("Tokens in / out", value: "\(short(usage.input)) / \(short(usage.output))")
        if usage.reasoning > 0 { LabeledContent("Thinking tokens", value: short(usage.reasoning)) }
        LabeledContent("Model calls", value: "\(usage.calls)")
        if let c = usage.cacheHitPct { LabeledContent("Cache hits", value: "\(c)%") }
        if let n = usage.compressions, n > 0 { LabeledContent("Compressions", value: "\(n)") }
        if let cost = usage.costUSD { LabeledContent("Cost", value: String(format: "$%.4f", cost)) }
    }

    private func short(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1e6) : n >= 1000 ? String(format: "%.1fk", Double(n) / 1e3) : "\(n)"
    }
}

// MARK: - Model picker

struct ModelPickerView: View {
    let providers: [ProviderOption]
    let loading: Bool
    let current: (provider: String, model: String)
    let onPick: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var expanded: Set<String> = []

    private var ordered: [ProviderOption] {
        providers.sorted { a, b in a.isCurrent != b.isCurrent ? a.isCurrent : a.name < b.name }
    }

    var body: some View {
        List {
            if loading && providers.isEmpty { ProgressView().frame(maxWidth: .infinity) }
            ForEach(ordered) { p in
                let all = filtered(p)
                if !all.isEmpty {
                    Section {
                        ForEach(visible(p, all), id: \.self) { m in row(p, m) }
                        if search.isEmpty && !expanded.contains(p.slug) && all.count > visible(p, all).count {
                            Button("Show all \(all.count) models") { expanded.insert(p.slug) }.font(.footnote)
                        }
                    } header: {
                        HStack {
                            Text(p.name)
                            if p.isCurrent { Text("current").font(.caption2).foregroundStyle(Theme.accent) }
                        }
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Search models")
        .navigationTitle("Model")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func filtered(_ p: ProviderOption) -> [String] {
        search.isEmpty ? p.models : p.models.filter { $0.localizedCaseInsensitiveContains(search) }
    }

    /// Long catalogs (e.g. 300 custom models) start collapsed to the featured ones.
    private func visible(_ p: ProviderOption, _ all: [String]) -> [String] {
        if !search.isEmpty || expanded.contains(p.slug) || all.count <= 15 { return all }
        var head = p.featured.isEmpty ? Array(all.prefix(10)) : p.featured
        if p.slug == current.provider, !head.contains(current.model), all.contains(current.model) { head.insert(current.model, at: 0) }
        return head
    }

    private func row(_ p: ProviderOption, _ m: String) -> some View {
        let selected = p.slug == current.provider && normalized(m) == normalized(current.model)
        let caps = p.caps[m]
        return Button {
            onPick(p.slug, m)
            dismiss()
        } label: {
            HStack {
                Text(m).foregroundStyle(.primary).lineLimit(1)
                Spacer()
                if caps?.fast == true { Image(systemName: "bolt.fill").font(.caption2).foregroundStyle(.yellow) }
                if caps?.reasoning == true { Image(systemName: "brain").font(.caption2).foregroundStyle(.secondary) }
                if selected { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
            }
        }
    }

    /// Hermes stores "claude-sonnet-5.5" as "claude-sonnet-5-5".
    private func normalized(_ s: String) -> String { s.replacingOccurrences(of: ".", with: "-").lowercased() }
}
