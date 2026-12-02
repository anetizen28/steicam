import AVFoundation
import CoreMedia

/// Обёртка над AVAssetWriter: один .mp4 (HEVC/H.264 + AAC).
/// Видео пишется через AVAssetWriterInputPixelBufferAdaptor (PTS задаём сами).
final class RecordingWriter: @unchecked Sendable {
    let url: URL
    let width: Int
    let height: Int
    let startTime: CMTime
    let hasAudio: Bool

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    let adaptor: AVAssetWriterInputPixelBufferAdaptor

    static let fallbackAudioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVNumberOfChannelsKey: 1,
        AVSampleRateKey: 44100,
        AVEncoderBitRateKey: 128_000
    ]

    static func videoSettings(codec: AVVideoCodecType, width: Int, height: Int, fps: Int) -> [String: Any] {
        let bitsPerPixel = (codec == .hevc) ? 0.10 : 0.15
        let bitrate = Int(Double(width * height) * Double(fps) * bitsPerPixel)
        var props: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps,
            AVVideoAllowFrameReorderingKey: false
        ]
        if codec == .h264 {
            props[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        return [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: props,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]
    }

    init(width: Int, height: Int, fps: Int, pixelFormat: OSType, audioSettings: [String: Any]?, startTime: CMTime) throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwitchCam60-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: fileURL)

        let w = try AVAssetWriter(outputURL: fileURL, fileType: .mp4)
        w.shouldOptimizeForNetworkUse = false

        var settings = RecordingWriter.videoSettings(codec: .hevc, width: width, height: height, fps: fps)
        if !w.canApply(outputSettings: settings, forMediaType: .video) {
            settings = RecordingWriter.videoSettings(codec: .h264, width: width, height: height, fps: fps)
        }

        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        vIn.expectsMediaDataInRealTime = true

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: attrs)

        guard w.canAdd(vIn) else { throw EngineError.writer("не удалось добавить видеовход") }
        w.add(vIn)

        var aIn: AVAssetWriterInput?
        if let audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if w.canAdd(input) {
                w.add(input)
                aIn = input
            }
        }

        self.url = fileURL
        self.width = width
        self.height = height
        self.startTime = startTime
        self.writer = w
        self.videoInput = vIn
        self.audioInput = aIn
        self.adaptor = ad
        self.hasAudio = (aIn != nil)
    }

    func start() throws {
        guard writer.startWriting() else {
            throw EngineError.writer(writer.error?.localizedDescription ?? "startWriting")
        }
        writer.startSession(atSourceTime: startTime)
    }

    var hasFailed: Bool { writer.status == .failed }
    var error: Error? { writer.error }

    @discardableResult
    func appendVideo(_ buffer: CVPixelBuffer, at pts: CMTime) -> Bool {
        guard writer.status == .writing, videoInput.isReadyForMoreMediaData else { return false }
        return adaptor.append(buffer, withPresentationTime: pts)
    }

    @discardableResult
    func appendAudio(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let audioInput, writer.status == .writing, audioInput.isReadyForMoreMediaData else { return false }
        return audioInput.append(sampleBuffer)
    }

    func finish(_ completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        guard writer.status == .writing else {
            completion(.failure(writer.error ?? EngineError.noFrames))
            return
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        let w = writer
        let fileURL = url
        w.finishWriting {
            if w.status == .completed {
                completion(.success(fileURL))
            } else {
                completion(.failure(w.error ?? EngineError.writer("finishWriting")))
            }
        }
    }

    func discard() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }
}
