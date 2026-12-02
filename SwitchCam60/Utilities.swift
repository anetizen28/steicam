import SwiftUI
import CoreImage
import CoreMedia
import AVFoundation

extension Color {
    /// #121214
    static let appBackground = Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 20.0 / 255.0)
}

extension CIImage {
    /// Масштабирует с сохранением пропорций так, чтобы заполнить rect (aspect fill), и обрезает по rect.
    func aspectFilled(to rect: CGRect) -> CIImage {
        let e = extent
        guard e.width > 0, e.height > 0 else { return self }
        let scale = max(rect.width / e.width, rect.height / e.height)
        let scaled = transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = rect.midX - scaled.extent.midX
        let dy = rect.midY - scaled.extent.midY
        return scaled
            .transformed(by: CGAffineTransform(translationX: dx, y: dy))
            .cropped(to: rect)
    }
}

/// Копия CMSampleBuffer с PTS (и DTS), уменьшенным на offset.
func retimedSampleBuffer(_ sampleBuffer: CMSampleBuffer, subtracting offset: CMTime) -> CMSampleBuffer? {
    var count: CMItemCount = 0
    CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
    guard count > 0 else { return nil }

    var timing = [CMSampleTimingInfo](
        repeating: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid),
        count: count
    )
    CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)

    for i in 0..<count {
        timing[i].presentationTimeStamp = CMTimeSubtract(timing[i].presentationTimeStamp, offset)
        if timing[i].decodeTimeStamp.isValid {
            timing[i].decodeTimeStamp = CMTimeSubtract(timing[i].decodeTimeStamp, offset)
        }
    }

    var result: CMSampleBuffer?
    let status = CMSampleBufferCreateCopyWithNewTiming(
        allocator: kCFAllocatorDefault,
        sampleBuffer: sampleBuffer,
        sampleTimingEntryCount: count,
        sampleTimingArray: &timing,
        sampleBufferOut: &result
    )
    return status == noErr ? result : nil
}
