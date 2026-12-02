import SwiftUI
import AVFoundation
import Photos
import UIKit

@MainActor
final class CameraViewModel: ObservableObject {

    struct Toast: Equatable {
        let id = UUID()
        let text: String
        let isError: Bool
    }

    // MARK: UI-состояние
    @Published private(set) var mode: CaptureMode = .single
    @Published private(set) var quality: VideoQuality = .hd1080
    @Published private(set) var layoutState = MultiLayoutState()
    @Published private(set) var isRecording = false
    @Published private(set) var isBusy = false
    @Published private(set) var isSaving = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var fps = 0
    @Published private(set) var torchOn = false
    @Published private(set) var torchAvailable = true
    @Published private(set) var cameraSummary = ""
    @Published private(set) var toast: Toast?
    @Published private(set) var permissionDenied = false
    @Published private(set) var multiPreviewVersion = 0
    @Published var showSafeZones = false

    // MARK: Движки
    let single = SingleCameraEngine()
    let multi = MultiCamEngine()

    private var generation = 0
    private var timerTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    init() {
        bindEngines()
    }

    var effectiveQuality: VideoQuality { mode == .dual ? .hd1080 : quality }

    var timeString: String {
        let s = Int(elapsed)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }

    private func bindEngines() {
        single.onFPS = { [weak self] value in Task { @MainActor in self?.fps = value } }
        multi.onFPS = { [weak self] value in Task { @MainActor in self?.fps = value } }
        single.onCameraInfo = { [weak self] info in Task { @MainActor in self?.apply(info) } }
        single.onRecordingError = { [weak self] text in Task { @MainActor in self?.recordingFailed(text) } }
        multi.onRecordingError = { [weak self] text in Task { @MainActor in self?.recordingFailed(text) } }
    }

    private func apply(_ info: EngineStartInfo) {
        cameraSummary = info.summary
        torchAvailable = info.hasTorch
        if !info.hasTorch { torchOn = false }
    }

    // MARK: - Разрешения и старт

    func prepare() async {
        let videoOK = await AVCaptureDevice.requestAccess(for: .video)
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        permissionDenied = !videoOK
        if videoOK { activate() }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        if phase == .background, isRecording {
            stopRecording()
        }
    }

    // MARK: - Режимы

    func setMode(_ newMode: CaptureMode) {
        guard !isRecording, newMode != mode else { return }
        if newMode == .dual && !MultiCamEngine.isSupported {
            showToast("Это устройство не поддерживает запись двух камер одновременно.", isError: true)
            return
        }
        mode = newMode
        activate()
    }

    func setQuality(_ newQuality: VideoQuality) {
        guard !isRecording, mode == .single, newQuality != quality else { return }
        quality = newQuality
        single.applyQuality(newQuality)
    }

    func setLayout(_ layout: MultiLayout) {
        layoutState.layout = layout
        multi.updateLayout(layoutState)
    }

    func setCorner(_ corner: PiPCorner) {
        layoutState.corner = corner
        multi.updateLayout(layoutState)
    }

    private func activate() {
        generation += 1
        let gen = generation
        let target = mode
        let q = effectiveQuality
        let single = self.single
        let multi = self.multi

        isBusy = true
        fps = 0
        torchOn = false
        cameraSummary = ""
        multi.updateLayout(layoutState)

        switch target {
        case .single:
            multi.stop { [weak self] in
                Task { @MainActor in
                    guard let self, gen == self.generation else { return }
                    single.start(quality: q) { result in
                        Task { @MainActor in self.activationFinished(result, generation: gen) }
                    }
                }
            }
        case .dual:
            single.stop { [weak self] in
                Task { @MainActor in
                    guard let self, gen == self.generation else { return }
                    multi.start { result in
                        Task { @MainActor in self.activationFinished(result, generation: gen) }
                    }
                }
            }
        }
    }

    private func activationFinished(_ result: Result<EngineStartInfo, Error>, generation gen: Int) {
        guard gen == generation else { return }
        isBusy = false
        switch result {
        case .success(let info):
            apply(info)
            multiPreviewVersion += 1
        case .failure(let error):
            showToast(error.localizedDescription, isError: true)
            if mode == .dual {
                mode = .single
                activate()
            }
        }
    }

    // MARK: - Кнопки

    func toggleTorch() {
        guard torchAvailable else { return }
        torchOn.toggle()
        if mode == .single { single.setTorch(torchOn) } else { multi.setTorch(torchOn) }
    }

    /// 1 камера: переключает объектив (в т.ч. во время записи). 2 камеры: меняет картинки местами.
    func switchOrSwapCamera() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch mode {
        case .single:
            single.switchCamera()
        case .dual:
            layoutState.isSwapped.toggle()
            multi.updateLayout(layoutState)
        }
    }

    func swapCameras() {
        guard mode == .dual else { return }
        switchOrSwapCamera()
    }

    // MARK: - Запись

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        guard !isBusy, !isSaving, !permissionDenied else { return }
        multi.updateLayout(layoutState)
        switch mode {
        case .single: single.startRecording()
        case .dual: multi.startRecording()
        }
        isRecording = true
        elapsed = 0
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        startTimer()
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        isSaving = true
        stopTimer()
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()

        let handler: @Sendable (Result<URL, Error>) -> Void = { [weak self] result in
            Task { @MainActor in await self?.finishRecording(result) }
        }
        switch mode {
        case .single: single.stopRecording(completion: handler)
        case .dual: multi.stopRecording(completion: handler)
        }
    }

    private func recordingFailed(_ text: String) {
        guard isRecording else { return }
        isRecording = false
        stopTimer()
        showToast(text, isError: true)
    }

    private func finishRecording(_ result: Result<URL, Error>) async {
        switch result {
        case .success(let url):
            do {
                try await PhotoSaver.saveVideo(at: url)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showToast("Сохранено в Фото", isError: false)
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showToast(error.localizedDescription, isError: true)
            }
            try? FileManager.default.removeItem(at: url)
        case .failure(let error):
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            showToast(error.localizedDescription, isError: true)
        }
        isSaving = false
    }

    private func startTimer() {
        timerTask?.cancel()
        let start = Date()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.elapsed = Date().timeIntervalSince(start)
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func stopTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    private func showToast(_ text: String, isError: Bool) {
        let t = Toast(text: text, isError: isError)
        toast = t
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            if self?.toast?.id == t.id { self?.toast = nil }
        }
    }
}
