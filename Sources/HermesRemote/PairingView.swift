import SwiftUI
import AVFoundation
import UIKit

struct PairingView: View {
    @EnvironmentObject var state: AppState
    @State private var scanning = false
    @State private var error: String?
    @State private var testing = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 72))
                    .foregroundStyle(Theme.accent)
                Text("Pair with your PC").font(.title.bold())
                Text("On your PC run\n`hermes-remote-pair`\nand scan the QR code it shows.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)

                VStack(spacing: 12) {
                    Button { scanning = true } label: {
                        Label("Scan QR code", systemImage: "camera").frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)

                    Button { pasteFromClipboard() } label: {
                        Label("Paste pairing code", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 40)
                .disabled(testing)

                if testing { ProgressView("Checking connection…") }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center).padding(.horizontal)
                }
                Spacer()
                Text("Keys are stored only in this iPhone's Keychain.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding()
            .sheet(isPresented: $scanning) {
                QRScannerView { code in
                    scanning = false
                    handle(code)
                }
                .ignoresSafeArea()
            }
        }
    }

    private func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string else {
            error = "Clipboard is empty."
            return
        }
        handle(text)
        UIPasteboard.general.string = ""   // don't leave secrets on the clipboard
    }

    private func handle(_ code: String) {
        error = nil
        let creds: Credentials
        do { creds = try Credentials.fromPairing(code) } catch {
            self.error = error.localizedDescription
            return
        }
        testing = true
        Task {
            do {
                _ = try await HermesAPI(creds: creds).checkConnection()
                // Also prove the live connection (the one Hermes Desktop uses) accepts us.
                let probe = GatewaySocket(creds: creds)
                defer { probe.disconnect() }
                _ = try await probe.call("session.list", ["limit": 1], timeout: 20)
                try state.pair(creds)
            } catch {
                self.error = "Couldn't connect: \(error.localizedDescription)"
            }
            testing = false
        }
    }
}

/// Minimal AVFoundation QR scanner.
struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let vc = ScannerController()
        vc.onCode = onCode
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let captureSession = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var done = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { granted ? self.setup() : self.showDenied() }
            }
        }

        private func showDenied() {
            let label = UILabel()
            label.text = "Camera access is off.\nEnable it in Settings → Hermes, or use Paste."
            label.numberOfLines = 0
            label.textAlignment = .center
            label.textColor = .white
            label.frame = view.bounds.insetBy(dx: 24, dy: 24)
            view.addSubview(label)
        }

        private func setup() {
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  captureSession.canAddInput(input) else { showDenied(); return }
            captureSession.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard captureSession.canAddOutput(output) else { return }
            captureSession.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: captureSession)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            preview = layer
            DispatchQueue.global(qos: .userInitiated).async { self.captureSession.startRunning() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if captureSession.isRunning { captureSession.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !done, let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let value = obj.stringValue else { return }
            done = true
            captureSession.stopRunning()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onCode?(value)
        }
    }
}
