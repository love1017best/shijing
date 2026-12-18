import Foundation
import SwiftUI

/// 扫电脑上「设置 › 手机遥控 › 扫码配对」显示的二维码。
/// 二维码里是 `shijing://pair?h=<IP>&p=<端口>&c=<配对码>`：扫到就拿配对码直接提交，
/// 电脑那边已经点过「显示二维码」了，不用再在电脑上确认。
struct QRScanView: View {
    let store: MacStore
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var error: String?
    /// 重新扫描：换一个 id 重建取景视图，之前的「扫到一次就停」也就复位了
    @State private var scanID = UUID()

    var body: some View {
        NavigationStack {
            ZStack {
                QRScannerRepresentable { text in
                    Task { await pair(text) }
                }
                .id(scanID)
                .ignoresSafeArea()

                VStack(spacing: 12) {
                    Spacer()
                    if busy {
                        ProgressView("正在配对…")
                            .padding(.horizontal, 18).padding(.vertical, 12)
                            .glassBackground(in: Capsule())
                    } else if let error {
                        VStack(spacing: 10) {
                            Text(error)
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                            Button("重新扫描") {
                                self.error = nil
                                scanID = UUID()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(18)
                        .glassBackground(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else {
                        Text("对准电脑上的配对二维码")
                            .font(.subheadline)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .glassBackground(in: Capsule())
                    }
                    Spacer().frame(height: 30)
                }
                .padding(.horizontal, 24)
                .allowsHitTesting(error != nil && !busy)
            }
            .navigationTitle("扫描二维码")
            .iOSInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
    }

    /// 从二维码里取出地址、配对码和可选的 TLS 证书指纹。
    static func parse(_ text: String) -> (address: MacAddress, code: String, tlsFingerprint: String?)? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "shijing", url.host() == "pair",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        func value(_ name: String) -> String? {
            comps.queryItems?.first { $0.name == name }?.value
        }
        guard let host = value("h"), !host.isEmpty,
              let portText = value("p"), let port = Int(portText), port > 0,
              let code = value("c"), code.count == 6 else { return nil }
        let fp = normalizeTLSFingerprint(value("fp"))
        return (MacAddress(host: host, port: port), code, fp)
    }

    private func pair(_ text: String) async {
        guard !busy else { return }
        guard let target = Self.parse(text) else {
            error = "这不是拾景的配对二维码。在电脑上打开拾景 › 设置 › 手机遥控 › 显示二维码。"
            return
        }
        busy = true
        defer { busy = false }
        do {
            let r = try await APIClient(address: target.address, token: nil, tlsFingerprint: target.tlsFingerprint)
                .pairFinish(code: target.code, device: PairView.defaultDeviceName, id: PairView.deviceID)
            store.add(
                name: r.name,
                serverID: r.serverId,
                serviceName: r.name,
                address: target.address,
                token: r.token,
                tlsFingerprint: r.tlsFp ?? target.tlsFingerprint
            )
            dismiss()
        } catch APIError.server(_, let msg) {
            error = msg
        } catch {
            self.error = RemoteSession.describe(error)
        }
    }
}

#if os(iOS)
@preconcurrency import AVFoundation
import UIKit

/// 相机取景 + 二维码识别。扫到第一个二维码就停住，交给外面去配对。
private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let vc = ScannerController()
        vc.onCode = onCode
        return vc
    }

    func updateUIViewController(_ vc: ScannerController, context: Context) {}
}

/// 将 AVCaptureSession 的启停封装在专用串行队列里，便于 deinit 与主线程安全调用。
private final class CaptureRunner: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.love1017best.shijing.qr.session")

    func start() {
        queue.async { [session] in
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }
}

private final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let runner = CaptureRunner()
    private var preview: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var fired = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                Task { @MainActor [weak self] in
                    guard let self, self.viewIfLoaded?.window != nil else { return }
                    if ok { self.start() } else { self.showDenied() }
                }
            }
        default:
            showDenied()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        runner.stop()
    }

    deinit {
        rotationObservation?.invalidate()
        runner.stop()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
        if let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview {
            applyPreviewRotation(angle)
        }
    }

    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let conn = preview?.connection, conn.isVideoRotationAngleSupported(angle) else { return }
        conn.videoRotationAngle = angle
    }

    private func start() {
        let session = runner.session
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            showDenied(camera: false)
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            showDenied(camera: false)
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        preview = layer

        // 跟随设备横竖屏同步取景旋转角度（覆盖普通 iPhone、iPad 与 iPhone Duo 全部方向）
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotationCoordinator = coordinator
        applyPreviewRotation(coordinator.videoRotationAngleForHorizonLevelPreview)
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, change in
            guard let angle = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.applyPreviewRotation(angle)
            }
        }

        // startRunning 会等相机准备好，放在专用串行队列上启停，避免快开快关时与 stopRunning 竞态
        runner.start()
    }

    private func showDenied(camera: Bool = true) {
        let label = UILabel()
        label.text = camera
            ? "没有相机权限。到「设置 › 隐私与安全性 › 相机」里允许拾景使用相机，或者回电脑上用手动配对码。"
            : "这台设备没有可用的相机。可以回电脑上用手动配对码。"
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: guide.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24),
        ])
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let text = obj.stringValue else { return }
        // 第 197 行已显式将 delegate 队列绑定为 .main
        MainActor.assumeIsolated {
            guard !fired else { return }
            fired = true
            runner.stop()
            onCode?(text)
        }
    }
}
#else
/// Mac 上做类型检查时用的占位（相机取景只在 iPhone 上有）。
private struct QRScannerRepresentable: View {
    let onCode: (String) -> Void
    var body: some View { Text("只在 iPhone 上可用") }
}
#endif
