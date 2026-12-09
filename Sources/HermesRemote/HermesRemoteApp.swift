import SwiftUI
import LocalAuthentication

@MainActor
final class AppState: ObservableObject {
    @Published var creds: Credentials?
    @Published var unlocked = false
    @Published var lockError: String?
    /// One shared live connection to the gateway (the protocol Hermes Desktop uses).
    @Published private(set) var gateway: GatewaySocket?

    var api: HermesAPI? { creds.map(HermesAPI.init) }

    init() {
        let saved = Keychain.load()
        // A v1 pairing has no live-session token: send the user back to pairing.
        creds = (saved?.hasLiveToken ?? false) ? saved : nil
        gateway = creds.map(GatewaySocket.init)
    }

    func pair(_ new: Credentials) throws {
        try Keychain.save(new)
        gateway?.disconnect()
        creds = new
        gateway = GatewaySocket(creds: new)
        unlocked = true
    }

    func unpair() {
        Keychain.delete()
        gateway?.disconnect()
        gateway = nil
        creds = nil
    }

    func lock() {
        unlocked = false
        gateway?.disconnect()   // no open socket while locked / backgrounded
    }

    /// Layer 0: the app itself needs Face ID / Touch ID or the phone passcode to open.
    func unlock() {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use Passcode"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            // No passcode set on the phone at all: refuse rather than open unprotected.
            lockError = "Set a passcode on your iPhone to use Hermes Remote."
            return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Hermes Remote") { ok, error in
            Task { @MainActor in
                self.unlocked = ok
                self.lockError = ok ? nil : (error as? LAError)?.code == .userCancel ? nil : error?.localizedDescription
            }
        }
    }
}

@main
struct HermesRemoteApp: App {
    @StateObject private var state = AppState()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
        .onChange(of: phase) { _, newPhase in
            // Re-lock whenever the app leaves the foreground.
            if newPhase == .background { state.lock() }
        }
    }
}

enum Theme {
    static let accent = Color(red: 0.98, green: 0.74, blue: 0.25)
    static let bubbleUser = Color(red: 0.98, green: 0.74, blue: 0.25).opacity(0.18)
    static let card = Color.white.opacity(0.06)
}

struct RootView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Group {
            if state.creds == nil {
                PairingView()
            } else if !state.unlocked {
                LockView()
            } else {
                SessionsView()
            }
        }
    }
}

struct LockView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 64))
                .foregroundStyle(Theme.accent)
            Text("Hermes Remote").font(.title.bold())
            Text("Locked").foregroundStyle(.secondary)
            if let e = state.lockError {
                Text(e).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center).padding(.horizontal)
            }
            Button {
                state.unlock()
            } label: {
                Label("Unlock", systemImage: "touchid").frame(maxWidth: 220).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        .onAppear { state.unlock() }
    }
}
