import AVFoundation
import CoreImage
import UIKit

/// Режим 2: AVCaptureMultiCamSession, обе камеры работают одновременно.
/// PiP: в файл пишется только текущая камера, переключение мгновенное и непрерывное.
/// Сплит: обе камеры в один файл (ведущая — основная, фронтальная даёт «последний кадр»).
final class MultiCamEngine: NSObject,
                            AVCaptureVideoDataOutputSampleBufferDelegate,
                            AVCaptureAudioDataOutputSampleBufferDelegate,
                            @unchecked Sendable {

    static var isSupported: Bool { AVCaptureMultiCamSession.isMultiCamSupported }
    static let outputSize = CGSize(width: 1080, height: 1920)

    var onFPS: (@Sendable (Int) -> Void)?
    var onRecordingError: (@Sendable (String) -> Void)?

    // MARK: Очереди
    private let sessionQueue = DispatchQueue(label: "com.switchcam.multi.session")
    /// Одна серийная очередь: кадры ОБЕИХ камер, звук, композитинг и запись.
    /// Так любая камера может быть ведущей, и переключение не требует синхронизации потоков.
    private let backQueue = DispatchQueue(label: "com.switchcam.multi.capture", qos: .userInitiated)

    // MARK: Общие данные под замком
    private let stateLock = NSLock()
    private var _previewLayers: (back: AVCaptureVideoPreviewLayer, front: AVCaptureVideoPreviewLayer)?
    private var _layoutState = MultiLayoutState()
    private var latestFront: CVPixelBuffer?

    var previewLayers: (back: AVCaptureVideoPreviewLayer, front: AVCaptureVideoPreviewLayer)? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _previewLayers
    }

    func updateLayout(_ state: MultiLayoutState) {
        stateLock.lock(); _layoutState = state; stateLock.unlock()
    }

    private func currentLayout() -> MultiLayoutState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _layoutState
    }

    // MARK: Сессия (sessionQueue)
    private var session: AVCaptureMultiCamSession?
    private var backDevice: AVCaptureDevice?
    private var backOutputRef: AVCaptureVideoDataOutput?
    private var frontOutputRef: AVCaptureVideoDataOutput?
    private var audioOutputRef: AVCaptureAudioDataOutput?
    private var activeFPS = 30
    private var torchWanted = false
    private var wantsRunning = false
    private var summary = ""

    // MARK: Запись (backQueue)
    private var recordingRequested = false
    private var recorder: RecordingWriter?
    private var lastVideoPTS: CMTime?
    private let compositor = MultiCamCompositor(outputSize: MultiCamEngine.outputSize)
    private var fpsCount = 0
    private var fpsWindowStart = CACurrentMediaTime()

    override init() {
        super.init()
        NotificationCenter.default.addObserver(forName: .captureSessionRuntimeError, object: nil, queue: nil) { [weak self] note in
            guard let self else { return }
            self.sessionQueue.async {
                guard let s = self.session, (note.object as? AVCaptureSession) === s else { return }
                if self.wantsRunning && !s.isRunning { s.startRunning() }
            }
        }
    }

    private struct Built {
        let session: AVCaptureMultiCamSession
        let backOutput: AVCaptureVideoDataOutput
        let frontOutput: AVCaptureVideoDataOutput
        let audioOutput: AVCaptureAudioDataOutput?
        let backLayer: AVCaptureVideoPreviewLayer
        let frontLayer: AVCaptureVideoPreviewLayer
        let backDevice: AVCaptureDevice
        let fps: Int
        let height: Int
    }

    // MARK: - Старт / стоп

    func start(completion: @escaping @Sendable (Result<EngineStartInfo, Error>) -> Void) {
        sessionQueue.async {
            guard Self.isSupported else {
                completion(.failure(EngineError.multiCamUnsupported))
                return
            }
            do {
                if self.session == nil {
                    let built = try self.buildWithFallback()
                    self.install(built)
                }
                self.wantsRunning = true
                if let s = self.session, !s.isRunning { s.startRunning() }
                completion(.success(EngineStartInfo(summary: self.summary, hasTorch: self.backDevice?.hasTorch ?? false)))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func stop(completion: @escaping @Sendable () -> Void) {
        sessionQueue.async {
            self.wantsRunning = false
            self.torchWanted = false
            self.applyTorch()
            if let s = self.session {
                if s.isRunning { s.stopRunning() }
                self.backOutputRef?.setSampleBufferDelegate(nil, queue: nil)
                self.frontOutputRef?.setSampleBufferDelegate(nil, queue: nil)
                self.audioOutputRef?.setSampleBufferDelegate(nil, queue: nil)
            }
            self.session = nil
            self.backDevice = nil
            self.backOutputRef = nil
            self.frontOutputRef = nil
            self.audioOutputRef = nil
            self.stateLock.lock()
            self._previewLayers = nil
            self.latestFront = nil
            self.stateLock.unlock()
            completion()
        }
    }

    func setTorch(_ on: Bool) {
        sessionQueue.async {
            self.torchWanted = on
            self.applyTorch()
        }
    }

    private func applyTorch() {
        guard let device = backDevice, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = (torchWanted && device.isTorchModeSupported(.on)) ? .on : .off
            device.unlockForConfiguration()
        } catch {}
    }

    // MARK: - Построение сессии

    /// Пробуем 1080p/60, затем 1080p/30, затем 720p/30 — пока не уложимся в hardwareCost/systemPressureCost <= 1.0.
    private func buildWithFallback() throws -> Built {
        let plans: [(height: Int, fps: Int)] = [(1080, 60), (1080, 30), (720, 30)]
        var lastError: Error = EngineError.hardwareCostExceeded
        for plan in plans {
            do {
                let built = try build(maxHeight: plan.height, targetFPS: plan.fps)
                if built.session.hardwareCost <= 1.0 && built.session.systemPressureCost <= 1.0 {
                    return built
                }
                lastError = EngineError.hardwareCostExceeded
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func install(_ built: Built) {
        session = built.session
        backDevice = built.backDevice
        backOutputRef = built.backOutput
        frontOutputRef = built.frontOutput
        audioOutputRef = built.audioOutput
        activeFPS = built.fps
        summary = "\(built.height)p · \(built.fps) fps · 2 камеры"
        stateLock.lock()
        _previewLayers = (built.backLayer, built.frontLayer)
        stateLock.unlock()
    }

    private func build(maxHeight: Int, targetFPS: Int) throws -> Built {
        guard let back = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw EngineError.noCamera
        }
        let frontCandidate = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        guard let front = frontCandidate else { throw EngineError.noCamera }

        guard let backPick = selectFormat(for: back, maxHeight: maxHeight, targetFPS: targetFPS),
              let frontPick = selectFormat(for: front, maxHeight: maxHeight, targetFPS: targetFPS) else {
            throw EngineError.noMultiCamFormat
        }
        try apply(backPick, to: back)
        try apply(frontPick, to: front)

        let session = AVCaptureMultiCamSession()
        let backPipe: (AVCaptureVideoDataOutput, AVCaptureVideoPreviewLayer)
        let frontPipe: (AVCaptureVideoDataOutput, AVCaptureVideoPreviewLayer)
        let audioOutput: AVCaptureAudioDataOutput?

        session.beginConfiguration()
        do {
            backPipe = try addVideoPipeline(to: session, device: back, queue: backQueue, mirrored: false)
            frontPipe = try addVideoPipeline(to: session, device: front, queue: backQueue, mirrored: true)
            audioOutput = addAudioPipeline(to: session)
        } catch {
            session.commitConfiguration()
            throw error
        }
        session.commitConfiguration()

        let height = Int(CMVideoFormatDescriptionGetDimensions(backPick.format.formatDescription).height)
        return Built(session: session, backOutput: backPipe.0, frontOutput: frontPipe.0, audioOutput: audioOutput,
                     backLayer: backPipe.1, frontLayer: frontPipe.1, backDevice: back,
                     fps: backPick.fps, height: height)
    }

    private struct FormatPick {
        let format: AVCaptureDevice.Format
        let fps: Int
    }

    /// Только форматы с isMultiCamSupported == true; 1080p (или ближайший ниже) с максимально возможным FPS.
    private func selectFormat(for device: AVCaptureDevice, maxHeight: Int, targetFPS: Int) -> FormatPick? {
        var candidates: [AVCaptureDevice.Format] = []
        var bestHeight: Int32 = 0
        for f in device.formats {
            guard f.isMultiCamSupported else { continue }
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { continue }
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard Int(d.height) <= maxHeight else { continue }
            candidates.append(f)
            if d.height > bestHeight { bestHeight = d.height }
        }

        var best: FormatPick?
        var bestWidth: Int32 = 0
        var bestBinned = false
        for f in candidates {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard d.height == bestHeight else { continue }
            let maxFPS = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30
            let fps = Int(min(Double(targetFPS), maxFPS).rounded(.down))
            var better = false
            if let current = best {
                if fps != current.fps { better = fps > current.fps }
                else if d.width != bestWidth { better = d.width > bestWidth }
                else { better = f.isVideoBinned && !bestBinned }
            } else {
                better = true
            }
            if better {
                best = FormatPick(format: f, fps: fps)
                bestWidth = d.width
                bestBinned = f.isVideoBinned
            }
        }
        return best
    }

    private func apply(_ pick: FormatPick, to device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = pick.format
        var duration = CMTime(value: 1, timescale: CMTimeScale(max(1, pick.fps)))
        if let range = pick.format.videoSupportedFrameRateRanges.first(where: { $0.maxFrameRate >= Double(pick.fps) }),
           CMTimeCompare(duration, range.minFrameDuration) < 0 {
            duration = range.minFrameDuration
        }
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
    }

    private func configure(_ connection: AVCaptureConnection, mirrored: Bool) {
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }

    private func addVideoPipeline(to session: AVCaptureMultiCamSession, device: AVCaptureDevice,
                                  queue: DispatchQueue, mirrored: Bool) throws
        -> (AVCaptureVideoDataOutput, AVCaptureVideoPreviewLayer) {

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw EngineError.cannotAdd("вход камеры") }
        session.addInputWithNoConnections(input)

        guard let port = input.ports(for: .video, sourceDeviceType: device.deviceType,
                                     sourceDevicePosition: device.position).first else {
            throw EngineError.cannotAdd("порт камеры")
        }

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw EngineError.cannotAdd("видеовыход") }
        session.addOutputWithNoConnections(output)

        let dataConnection = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(dataConnection) else { throw EngineError.cannotAdd("соединение камеры") }
        session.addConnection(dataConnection)
        configure(dataConnection, mirrored: mirrored)

        let layer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
        layer.videoGravity = .resizeAspectFill
        let previewConnection = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
        guard session.canAddConnection(previewConnection) else { throw EngineError.cannotAdd("соединение превью") }
        session.addConnection(previewConnection)
        configure(previewConnection, mirrored: mirrored)

        return (output, layer)
    }

    private func addAudioPipeline(to session: AVCaptureMultiCamSession) -> AVCaptureAudioDataOutput? {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let mic = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: mic),
              session.canAddInput(input) else { return nil }
        session.addInputWithNoConnections(input)
        guard let port = input.ports.first(where: { $0.mediaType == .audio }) else { return nil }

        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: backQueue)
        guard session.canAddOutput(output) else { return nil }
        session.addOutputWithNoConnections(output)

        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(connection) else { return nil }
        session.addConnection(connection)
        return output
    }

    // MARK: - Запись

    func startRecording() {
        backQueue.async {
            self.recorder?.discard()
            self.recorder = nil
            self.lastVideoPTS = nil
            self.recordingRequested = true
        }
    }

    func stopRecording(completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        backQueue.async {
            self.recordingRequested = false
            guard let rec = self.recorder else {
                completion(.failure(EngineError.noFrames))
                return
            }
            self.recorder = nil
            rec.finish(completion)
        }
    }

    private func abortRecording(_ message: String) {
        recordingRequested = false
        recorder?.discard()
        recorder = nil
        onRecordingError?(message)
    }

    // MARK: - Делегаты

    private enum CameraSource { case back, front }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === backOutputRef {
            handleVideo(sampleBuffer, source: .back)
        } else if output === frontOutputRef {
            handleVideo(sampleBuffer, source: .front)
        } else if output === audioOutputRef {
            handleAudio(sampleBuffer)
        }
    }

    private func tickFPS() {
        fpsCount += 1
        let now = CACurrentMediaTime()
        let elapsed = now - fpsWindowStart
        if elapsed >= 1.0 {
            let value = Int((Double(fpsCount) / elapsed).rounded())
            fpsCount = 0
            fpsWindowStart = now
            onFPS?(value)
        }
    }

    /// PiP: в файл пишется ТОЛЬКО текущая камера, ведущая по таймингам — она же.
    ///      Смена камеры мгновенная: обе камеры уже работают, просто меняется ведущая — паузы и склейки нет.
    /// Сплит: ведущая — основная, на каждый её кадр склеиваются обе половины.
    private func handleVideo(_ sampleBuffer: CMSampleBuffer, source: CameraSource) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let state = currentLayout()

        if source == .front {
            stateLock.lock()
            latestFront = buffer
            stateLock.unlock()
        }

        let driver: CameraSource = (state.layout == .pip && state.isSwapped) ? .front : .back
        guard source == driver else { return }

        tickFPS()
        guard recordingRequested else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if recorder == nil {
            do {
                var audioSettings: [String: Any]?
                if let ao = audioOutputRef, ao.connection(with: .audio) != nil {
                    audioSettings = (ao.recommendedAudioSettingsForAssetWriter(writingTo: .mp4) as? [String: Any])
                        ?? RecordingWriter.fallbackAudioSettings
                }
                let rec = try RecordingWriter(
                    width: Int(MultiCamEngine.outputSize.width),
                    height: Int(MultiCamEngine.outputSize.height),
                    fps: activeFPS,
                    pixelFormat: kCVPixelFormatType_32BGRA,
                    audioSettings: audioSettings,
                    startTime: pts
                )
                try rec.start()
                recorder = rec
                lastVideoPTS = nil
            } catch {
                abortRecording(error.localizedDescription)
                return
            }
        }
        guard let rec = recorder else { return }
        if rec.hasFailed {
            abortRecording(rec.error?.localizedDescription ?? "Ошибка записи")
            return
        }

        // PTS должны строго расти (при смене камеры кадр с «опоздавшим» PTS просто пропускаем).
        if let last = lastVideoPTS, CMTimeCompare(pts, last) <= 0 { return }
        guard let pool = rec.adaptor.pixelBufferPool else { return }

        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) == kCVReturnSuccess,
              let outBuffer = output else { return }

        switch state.layout {
        case .pip:
            compositor.render(primary: buffer, secondary: nil, state: state, into: outBuffer)
        case .split:
            stateLock.lock()
            let front = latestFront
            stateLock.unlock()
            let primary: CVPixelBuffer? = state.isSwapped ? front : buffer
            let secondary: CVPixelBuffer? = state.isSwapped ? buffer : front
            compositor.render(primary: primary, secondary: secondary, state: state, into: outBuffer)
        }

        if rec.appendVideo(outBuffer, at: pts) {
            lastVideoPTS = pts
        }
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard recordingRequested, let rec = recorder, rec.hasAudio else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard CMTimeCompare(pts, rec.startTime) >= 0 else { return }
        rec.appendAudio(sampleBuffer)
    }
}
