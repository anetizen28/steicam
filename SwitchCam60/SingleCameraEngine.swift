import AVFoundation
import CoreImage
import UIKit

/// Режим 1: одна камера, честные 60 FPS, переключение основной/фронтальной прямо во время записи
/// в один непрерывный .mp4. AVCaptureSession + VideoDataOutput + AudioDataOutput + AVAssetWriter.
final class SingleCameraEngine: NSObject,
                                AVCaptureVideoDataOutputSampleBufferDelegate,
                                AVCaptureAudioDataOutputSampleBufferDelegate,
                                @unchecked Sendable {

    // MARK: Публичный интерфейс
    let session = AVCaptureSession()
    var onFPS: (@Sendable (Int) -> Void)?
    var onCameraInfo: (@Sendable (EngineStartInfo) -> Void)?
    var onRecordingError: (@Sendable (String) -> Void)?

    // MARK: Очереди
    private let sessionQueue = DispatchQueue(label: "com.switchcam.single.session")
    private let dataQueue = DispatchQueue(label: "com.switchcam.single.data", qos: .userInitiated)

    // MARK: Состояние сессии (только sessionQueue)
    private var videoDeviceInput: AVCaptureDeviceInput?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var currentPosition: AVCaptureDevice.Position = .back
    private var quality: VideoQuality = .hd1080
    private var lockedFPS = 60
    private var isConfigured = false
    private var torchWanted = false
    private var wantsRunning = false

    // MARK: Состояние записи (только dataQueue)
    private var recordingRequested = false
    private var recorder: RecordingWriter?
    private var isSwitching = false
    private var resumeFixPending = false
    private var timeOffset = CMTime.zero
    private var lastRawVideoEnd = CMTime.zero
    private var audioGate = CMTime.zero
    private var audioOverlapCheck = false
    private var lastAudioEnd = CMTime.zero
    private var fpsCount = 0
    private var fpsWindowStart = CACurrentMediaTime()
    private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])

    override init() {
        super.init()
        NotificationCenter.default.addObserver(forName: .captureSessionRuntimeError, object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async {
                if self.wantsRunning && !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    // MARK: - Старт / стоп сессии

    func start(quality: VideoQuality, completion: @escaping @Sendable (Result<EngineStartInfo, Error>) -> Void) {
        sessionQueue.async {
            do {
                self.quality = quality
                try self.configureSessionIfNeeded()
                if let device = self.videoDeviceInput?.device {
                    self.configure60FPS(for: device)
                }
                self.configureConnections()
                self.wantsRunning = true
                if !self.session.isRunning { self.session.startRunning() }
                self.applyTorch()
                self.postReconfigured()
                completion(.success(self.currentInfo()))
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
            if self.session.isRunning { self.session.stopRunning() }
            completion()
        }
    }

    func applyQuality(_ newQuality: VideoQuality) {
        sessionQueue.async {
            self.quality = newQuality
            guard let device = self.videoDeviceInput?.device else { return }
            self.configure60FPS(for: device)
            self.configureConnections()
            self.postReconfigured()
            self.onCameraInfo?(self.currentInfo())
        }
    }

    func setTorch(_ on: Bool) {
        sessionQueue.async {
            self.torchWanted = on
            self.applyTorch()
        }
    }

    // MARK: - Конфигурация

    private static func camera(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }

    private func configureSessionIfNeeded() throws {
        guard !isConfigured else { return }

        session.beginConfiguration()
        do {
            guard let device = Self.camera(for: .back) else { throw EngineError.noCamera }
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { throw EngineError.cannotAdd("вход камеры") }
            session.addInput(input)
            videoDeviceInput = input
            currentPosition = .back

            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let mic = AVCaptureDevice.default(for: .audio),
               let micInput = try? AVCaptureDeviceInput(device: mic),
               session.canAddInput(micInput) {
                session.addInput(micInput)
            }

            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = false
            videoOutput.setSampleBufferDelegate(self, queue: dataQueue)
            guard session.canAddOutput(videoOutput) else { throw EngineError.cannotAdd("видеовыход") }
            session.addOutput(videoOutput)

            audioOutput.setSampleBufferDelegate(self, queue: dataQueue)
            if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
        } catch {
            session.commitConfiguration()
            throw error
        }
        session.commitConfiguration()
        isConfigured = true
    }

    /// Выбирает формат 1080p/4K с maxFrameRate >= 60 и жёстко фиксирует длительность кадра на 1/60.
    /// Вызывается при старте и после КАЖДОГО переключения камеры.
    @discardableResult
    func configure60FPS(for device: AVCaptureDevice) -> (width: Int, height: Int, fps: Int) {
        var targets: [(Int32, Int32)] = [(quality.landscapeWidth, quality.landscapeHeight)]
        if quality == .uhd4k { targets.append((1920, 1080)) }

        var chosen: AVCaptureDevice.Format?
        for t in targets {
            if let f = bestFormat(on: device, width: t.0, height: t.1, minFPS: 60, preferHighestFPS: false) {
                chosen = f
                break
            }
        }
        if chosen == nil {
            // 60 fps недоступно — берём формат нужного размера с максимальным FPS (UI покажет реальный FPS).
            chosen = bestFormat(on: device, width: quality.landscapeWidth, height: quality.landscapeHeight,
                                minFPS: 1, preferHighestFPS: true)
        }
        guard let format = chosen else {
            let d = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            return (Int(d.width), Int(d.height), lockedFPS)
        }

        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            if format.isVideoHDRSupported {
                device.automaticallyAdjustsVideoHDREnabled = false
                device.isVideoHDREnabled = false
            }
            let ranges = format.videoSupportedFrameRateRanges
            let maxFPS = ranges.map { $0.maxFrameRate }.max() ?? 30
            let fps = Int(min(60.0, maxFPS).rounded(.down))
            var duration = CMTime(value: 1, timescale: CMTimeScale(fps))
            if let r = ranges.first(where: { $0.maxFrameRate >= Double(fps) }),
               CMTimeCompare(duration, r.minFrameDuration) < 0 {
                duration = r.minFrameDuration
            }
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
            lockedFPS = fps
        } catch {
            onRecordingError?("Не удалось зафиксировать FPS: \(error.localizedDescription)")
        }
        let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return (Int(d.width), Int(d.height), lockedFPS)
    }

    private func bestFormat(on device: AVCaptureDevice, width: Int32, height: Int32,
                            minFPS: Double, preferHighestFPS: Bool) -> AVCaptureDevice.Format? {
        var best: AVCaptureDevice.Format?
        var bestMax = preferHighestFPS ? 0.0 : Double.greatestFiniteMagnitude
        for f in device.formats {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard d.width == width, d.height == height else { continue }
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { continue }
            let maxFPS = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            guard maxFPS >= minFPS else { continue }
            let better = preferHighestFPS ? (maxFPS > bestMax) : (maxFPS < bestMax)
            if better {
                best = f
                bestMax = maxFPS
            }
        }
        return best
    }

    /// Повторяется после каждой пересборки сессии: соединения пересоздаются.
    private func configureConnections() {
        guard let connection = videoOutput.connection(with: .video) else { return }
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = (currentPosition == .front)
        }
    }

    private func applyTorch() {
        guard let device = videoDeviceInput?.device else { return }
        guard device.hasTorch else {
            torchWanted = false
            return
        }
        do {
            try device.lockForConfiguration()
            if torchWanted, device.isTorchModeSupported(.on) {
                device.torchMode = .on
            } else {
                device.torchMode = .off
            }
            device.unlockForConfiguration()
        } catch {}
    }

    private func currentInfo() -> EngineStartInfo {
        var summary = ""
        var hasTorch = false
        if let device = videoDeviceInput?.device {
            let d = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let res = d.height >= 2160 ? "4K" : "\(d.height)p"
            summary = "\(res) · \(lockedFPS) fps"
            hasTorch = device.hasTorch
        }
        return EngineStartInfo(summary: summary, hasTorch: hasTorch)
    }

    private func postReconfigured() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .singleCameraReconfigured, object: nil)
        }
    }

    // MARK: - Переключение камеры (во время записи тоже)

    func switchCamera() {
        sessionQueue.async {
            guard self.isConfigured, let oldInput = self.videoDeviceInput else { return }
            let newPosition: AVCaptureDevice.Position = (self.currentPosition == .back) ? .front : .back
            guard let newDevice = Self.camera(for: newPosition),
                  let newInput = try? AVCaptureDeviceInput(device: newDevice) else { return }

            // 1) Ставим приём буферов на паузу (запись в файл продолжается, но семплы не пишутся).
            self.dataQueue.sync { self.isSwitching = true }

            // 2) Смена входа.
            self.session.beginConfiguration()
            self.session.removeInput(oldInput)
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.videoDeviceInput = newInput
                self.currentPosition = newPosition
            } else {
                self.session.addInput(oldInput)
            }
            self.session.commitConfiguration()

            // 3) Заново лочим 60 FPS и настраиваем соединение.
            if let device = self.videoDeviceInput?.device {
                self.configure60FPS(for: device)
            }
            self.configureConnections()
            self.applyTorch()
            self.postReconfigured()
            self.onCameraInfo?(self.currentInfo())

            // 4) Возобновляем: первый видеокадр после паузы пересчитает timeOffset.
            self.dataQueue.async {
                self.resumeFixPending = true
                self.isSwitching = false
            }
        }
    }

    // MARK: - Запись

    func startRecording() {
        dataQueue.async {
            self.recorder?.discard()
            self.recorder = nil
            self.timeOffset = .zero
            self.resumeFixPending = false
            self.audioOverlapCheck = false
            self.lastAudioEnd = .zero
            self.recordingRequested = true
        }
    }

    func stopRecording(completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        dataQueue.async {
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

    // MARK: - Делегаты (dataQueue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            handleVideo(sampleBuffer)
        } else if output === audioOutput {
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

    private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        tickFPS()
        guard recordingRequested, !isSwitching else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        var frameDuration = CMSampleBufferGetDuration(sampleBuffer)
        if !frameDuration.isNumeric || CMTimeCompare(frameDuration, .zero) <= 0 {
            frameDuration = CMTime(value: 1, timescale: 60)
        }

        // Writer создаётся по первому кадру: размер берём из реального буфера.
        if recorder == nil {
            do {
                var audioSettings: [String: Any]?
                if audioOutput.connection(with: .audio) != nil {
                    audioSettings = (audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mp4) as? [String: Any])
                        ?? RecordingWriter.fallbackAudioSettings
                }
                let rec = try RecordingWriter(
                    width: CVPixelBufferGetWidth(pixelBuffer),
                    height: CVPixelBufferGetHeight(pixelBuffer),
                    fps: 60,
                    pixelFormat: CVPixelBufferGetPixelFormatType(pixelBuffer),
                    audioSettings: audioSettings,
                    startTime: rawPTS
                )
                try rec.start()
                recorder = rec
                timeOffset = .zero
                resumeFixPending = false
                audioGate = rawPTS
                lastRawVideoEnd = rawPTS
                lastAudioEnd = .zero
                audioOverlapCheck = false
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

        // Первый кадр после переключения: вычисляем длительность паузы и копим timeOffset.
        if resumeFixPending {
            let gap = CMTimeSubtract(rawPTS, lastRawVideoEnd)
            if CMTimeCompare(gap, .zero) > 0 {
                timeOffset = CMTimeAdd(timeOffset, gap)
            }
            resumeFixPending = false
            audioGate = rawPTS
            audioOverlapCheck = true
        }

        let adjustedPTS = CMTimeSubtract(rawPTS, timeOffset)

        var bufferToWrite = pixelBuffer
        if CVPixelBufferGetWidth(pixelBuffer) != rec.width || CVPixelBufferGetHeight(pixelBuffer) != rec.height {
            // Другая камера отдала другой размер — приводим к размеру файла.
            guard let scaled = scaledBuffer(from: pixelBuffer, for: rec) else { return }
            bufferToWrite = scaled
        }

        if rec.appendVideo(bufferToWrite, at: adjustedPTS) {
            lastRawVideoEnd = CMTimeAdd(rawPTS, frameDuration)
        }
    }

    private func scaledBuffer(from source: CVPixelBuffer, for rec: RecordingWriter) -> CVPixelBuffer? {
        guard let pool = rec.adaptor.pixelBufferPool else { return nil }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) == kCVReturnSuccess,
              let out = output else { return nil }
        let rect = CGRect(x: 0, y: 0, width: rec.width, height: rec.height)
        let image = CIImage(cvPixelBuffer: source).aspectFilled(to: rect)
        ciContext.render(image, to: out)
        return out
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard recordingRequested, !isSwitching, !resumeFixPending, let rec = recorder, rec.hasAudio else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        // Не пишем звук раньше старта сессии и раньше первого видеокадра после паузы.
        guard CMTimeCompare(rawPTS, audioGate) >= 0 else { return }
        guard let adjusted = retimedSampleBuffer(sampleBuffer, subtracting: timeOffset) else { return }

        let adjustedPTS = CMSampleBufferGetPresentationTimeStamp(adjusted)
        if audioOverlapCheck {
            // Первый буфер после склейки не должен налезать на предыдущий.
            if CMTimeCompare(adjustedPTS, lastAudioEnd) < 0 { return }
            audioOverlapCheck = false
        }
        if rec.appendAudio(adjusted) {
            lastAudioEnd = CMTimeAdd(adjustedPTS, CMSampleBufferGetDuration(adjusted))
        }
    }
}
