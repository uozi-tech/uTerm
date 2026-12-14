import AVFoundation
import SwiftUI
import UIKit

/// 配对向导里的「扫描二维码」一页：扫 Mac 上「连接手机」显示的配对二维码。
/// 扫到 uTerm 的配对码就交给调用方，别的码提示一句继续扫。
struct RemotePairingCameraPane: View {
    let onScanned: (RemotePairingInvitation) -> Void
    /// 扫到的是中继配置（Mac 设置 › 远程控制 › 公网接入的二维码）。
    var onRelayConfig: ((RemoteRelayConfig) -> Void)? = nil

    @State private var access: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var note: String?
    /// 有没有可用的相机：进页时在 `.task` 里查一次（`AVCaptureDevice.default` 要问系统，别放在 body 里每次重算）。nil = 还没查。
    @State private var hasCamera: Bool?

    var body: some View {
        content
            .task {
                hasCamera = AVCaptureDevice.default(for: .video) != nil
                if access == .notDetermined {
                    _ = await AVCaptureDevice.requestAccess(for: .video)
                    access = AVCaptureDevice.authorizationStatus(for: .video)
                }
            }
    }

    @ViewBuilder private var content: some View {
        switch access {
        case .authorized:
            if hasCamera == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if hasCamera == false {
                message(String(localized: "这台设备没有可用的相机"))
            } else {
                ZStack(alignment: .bottom) {
                    QRCodeCamera { text in
                        if let config = RemoteRelayConfig(scanned: text), let onRelayConfig {
                            onRelayConfig(config)
                            return true
                        }
                        guard let invitation = RemotePairingInvitation(scanned: text) else {
                            note = String(localized: "这不是 uTerm 的配对码")
                            return false
                        }
                        onScanned(invitation)
                        return true
                    }
                    .ignoresSafeArea(edges: .bottom)
                    Text(note ?? String(localized: "在 Mac 的 uTerm 中点「连接手机」"))
                        .font(M.sans(14, weight: .medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background { Capsule().fill(.black.opacity(0.6)) }
                        .padding(.bottom, 40).padding(.horizontal, 24)
                }
            }
        case .notDetermined:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            VStack(spacing: 16) {
                message(String(localized: "uTerm 没有相机权限。前往「设置」允许 uTerm 访问相机。"))
                MBtn(title: String(localized: "打开设置"), kind: .primary, height: 42) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .fixedSize()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(M.sans(15))
            .foregroundStyle(M.text2)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 后置相机取景 + 二维码识别。`onCode` 返回 true = 收下了，停止识别。扫入组邀请（`RemoteGroupInviteScanner`）也用它。
struct QRCodeCamera: UIViewControllerRepresentable {
    let onCode: (String) -> Bool

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onCode = onCode
    }

    final class Controller: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Bool)?
        private let session = AVCaptureSession()
        /// 开关会话的串行队列（Apple 的写法）：放在并发的全局队列上，很快地进出时 `stopRunning` 可能比
        /// `startRunning` 先跑，摄像头就一直开着。
        private let sessionQueue = DispatchQueue(label: "com.uozi.uTerm.pairing-scanner.session")
        private var preview: AVCaptureVideoPreviewLayer?
        /// 取景画面的旋转：按相机装在机身上的方向和此刻的姿态（含屏幕方向）算角度，跟着转。
        /// 不设时预览一直是传感器的原始方向，横握或倒握时画面是歪的。
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var rotationObservation: NSKeyValueObservation?
        private var finished = false
        /// 同一个不认识的码不反复提示。
        private var lastRejected: String?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let preview = AVCaptureVideoPreviewLayer(session: session)
            preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
            self.preview = preview
            let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
            self.rotation = rotation
            applyRotation(rotation.videoRotationAngleForHorizonLevelPreview)
            rotationObservation = rotation.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) {
                [weak self] _, change in
                guard let angle = change.newValue else { return }
                DispatchQueue.main.async { self?.applyRotation(angle) }
            }
        }

        private func applyRotation(_ angle: CGFloat) {
            guard let connection = preview?.connection, connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            let box = CaptureSessionBox(session: session)
            sessionQueue.async { box.session.startRunning() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let box = CaptureSessionBox(session: session)
            sessionQueue.async { box.session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !finished,
                  let text = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue,
                  text != lastRejected else { return }
            if onCode?(text) == true {
                finished = true
                MHaptics.notify(.success)
            } else {
                lastRejected = text
            }
        }
    }
}

/// `AVCaptureSession` 没标 `Sendable`，但 `startRunning()` / `stopRunning()` 会阻塞，Apple 的要求本来就是
/// 放到后台队列调——跨线程调这两个方法是它支持的用法。只为把会话带进后台闭包，别拿它跨线程改配置。
nonisolated private struct CaptureSessionBox: @unchecked Sendable {
    let session: AVCaptureSession
}
