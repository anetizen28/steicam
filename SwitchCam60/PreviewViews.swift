import SwiftUI
import AVFoundation
import UIKit

// MARK: - Режим «1 камера»: AVCaptureVideoPreviewLayer как backing-слой UIView

/// layerClass = AVCaptureVideoPreviewLayer: размер слоя всегда равен bounds вида (его ведёт UIKit),
/// поэтому нулевого/устаревшего frame быть не может.
final class CameraPreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    private var session: AVCaptureSession?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        previewLayer.videoGravity = .resizeAspectFill

        // Движок шлёт это после commitConfiguration + configure60FPS (старт, смена камеры, смена 1080p/4K).
        NotificationCenter.default.addObserver(self, selector: #selector(handleReconfigured),
                                               name: .singleCameraReconfigured, object: nil)
        // Система шлёт это, когда сессия реально начала выдавать кадры.
        NotificationCenter.default.addObserver(self, selector: #selector(handleSessionStarted(_:)),
                                               name: .captureSessionDidStart, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Привязывает актуальную сессию к слою превью (вызывать на главном потоке).
    func bind(_ newSession: AVCaptureSession) {
        session = newSession
        if previewLayer.session !== newSession {
            previewLayer.session = newSession
        }
        applyConnectionSettings()
    }

    @objc private func handleReconfigured() {
        DispatchQueue.main.async { [weak self] in
            self?.refresh(forceRebind: false)
        }
    }

    @objc private func handleSessionStarted(_ note: Notification) {
        let started = note.object as? AVCaptureSession
        DispatchQueue.main.async { [weak self] in
            guard let self, let current = self.session, started === current else { return }
            self.refresh(forceRebind: true)
        }
    }

    private func refresh(forceRebind: Bool) {
        guard let session else { return }
        if forceRebind {
            // Отвязка/привязка заново пересоздаёт соединение слоя с уже настроенной и запущенной сессией.
            previewLayer.session = nil
        }
        if previewLayer.session !== session {
            previewLayer.session = session
        }
        applyConnectionSettings()
    }

    /// Соединение превью пересоздаётся при каждой смене входа — настройки нужно ставить заново.
    private func applyConnectionSettings() {
        guard let connection = previewLayer.connection else { return }
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        if connection.isVideoMirroringSupported {
            let position = connection.inputPorts.first?.sourceDevicePosition ?? .back
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = (position == .front)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyConnectionSettings()
    }
}

struct SingleCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> CameraPreviewUIView {
        let view = CameraPreviewUIView()
        view.bind(session)
        return view
    }

    func updateUIView(_ uiView: CameraPreviewUIView, context: Context) {
        let session = self.session
        DispatchQueue.main.async {
            uiView.bind(session)
        }
    }
}

// MARK: - Режим «2 камеры»: хост для готового AVCaptureVideoPreviewLayer (NoConnection)

/// Держит внешний слой превью и на каждой раскладке растягивает его на bounds.
final class PreviewLayerHostView: UIView {
    private var hostedLayer: CALayer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setLayer(_ newLayer: CALayer?) {
        guard hostedLayer !== newLayer else { return }
        if let old = hostedLayer, old.superlayer === layer {
            old.removeFromSuperlayer()
        }
        hostedLayer = newLayer
        if let newLayer {
            (newLayer as? AVCaptureVideoPreviewLayer)?.videoGravity = .resizeAspectFill
            layer.addSublayer(newLayer)   // если слой был в другом хосте — он переедет сюда
            fitLayer()
        }
    }

    private func fitLayer() {
        guard let hostedLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostedLayer.frame = bounds
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fitLayer()
    }
}

struct PreviewLayerView: UIViewRepresentable {
    let layer: CALayer?

    func makeUIView(context: Context) -> PreviewLayerHostView {
        let view = PreviewLayerHostView()
        view.setLayer(layer)
        return view
    }

    func updateUIView(_ uiView: PreviewLayerHostView, context: Context) {
        uiView.setLayer(layer)
    }
}

/// «2 камеры»: PiP (основная на весь контейнер, вторая — в круглом «кружке», тап = смена камер,
/// перетаскивание по углам) и Сплит (VStack пополам). Геометрия PiP та же, что в записи (PiPGeometry).
struct MultiCamPreview: View {
    @ObservedObject var vm: CameraViewModel
    @State private var dragOffset: CGSize = .zero

    var body: some View {
        let _ = vm.multiPreviewVersion   // слои появляются после старта сессии — обновляемся по этому счётчику
        let layers = vm.multi.previewLayers
        let state = vm.layoutState
        let primary: AVCaptureVideoPreviewLayer? = state.isSwapped ? layers?.front : layers?.back
        let secondary: AVCaptureVideoPreviewLayer? = state.isSwapped ? layers?.back : layers?.front

        ZStack {
            Color.black
            switch state.layout {
            case .pip:
                pipView(primary: primary, secondary: secondary, corner: state.corner)
            case .split:
                splitView(primary: primary, secondary: secondary)
            }
        }
    }

    private func splitView(primary: AVCaptureVideoPreviewLayer?, secondary: AVCaptureVideoPreviewLayer?) -> some View {
        VStack(spacing: 2) {
            PreviewLayerView(layer: primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            PreviewLayerView(layer: secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func pipView(primary: AVCaptureVideoPreviewLayer?, secondary: AVCaptureVideoPreviewLayer?,
                         corner: PiPCorner) -> some View {
        GeometryReader { geo in
            let size = geo.size
            let mini = PiPGeometry.rect(in: size, corner: corner)
            let border = mini.width * PiPGeometry.borderFraction

            ZStack(alignment: .topLeading) {
                PreviewLayerView(layer: primary)
                    .frame(width: size.width, height: size.height)

                ZStack {
                    PreviewLayerView(layer: secondary)
                    Color.clear.contentShape(Rectangle())
                }
                .frame(width: mini.width, height: mini.height)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.9), lineWidth: border)
                )
                .offset(x: mini.minX + dragOffset.width, y: mini.minY + dragOffset.height)
                .onTapGesture {
                    vm.swapCameras()
                }
                .gesture(
                    DragGesture(minimumDistance: 8)
                        .onChanged { value in
                            dragOffset = value.translation
                        }
                        .onEnded { value in
                            let center = CGPoint(x: mini.midX + value.translation.width,
                                                 y: mini.midY + value.translation.height)
                            let target = PiPGeometry.nearestCorner(toCenter: center, in: size)
                            withAnimation(.easeOut(duration: 0.2)) {
                                vm.setCorner(target)
                                dragOffset = .zero
                            }
                        }
                )
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }
}
