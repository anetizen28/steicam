import CoreImage
import CoreVideo
import CoreGraphics

/// Собирает кадр для записи размером 1080x1920 (GPU, Core Image).
/// PiP: в файле только одна (текущая) камера на весь кадр — вторая камера НЕ пишется.
/// Сплит: две камеры, верх/низ ровно 50/50.
/// Используется только из одной очереди — потокобезопасность не требуется.
final class MultiCamCompositor {
    let outputSize: CGSize
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    init(outputSize: CGSize) {
        self.outputSize = outputSize
    }

    func render(primary: CVPixelBuffer?, secondary: CVPixelBuffer?, state: MultiLayoutState, into out: CVPixelBuffer) {
        let width = outputSize.width
        let height = outputSize.height
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        let black = CIImage(color: CIColor.black).cropped(to: full)
        var result = black

        switch state.layout {
        case .pip:
            if let primary {
                result = CIImage(cvPixelBuffer: primary).aspectFilled(to: full).composited(over: black)
            }
        case .split:
            // В координатах Core Image начало внизу: верхняя половина имеет бОльший y.
            let topRect = CGRect(x: 0, y: height / 2, width: width, height: height / 2)
            let bottomRect = CGRect(x: 0, y: 0, width: width, height: height / 2)
            if let primary {
                result = CIImage(cvPixelBuffer: primary).aspectFilled(to: topRect).composited(over: result)
            }
            if let secondary {
                result = CIImage(cvPixelBuffer: secondary).aspectFilled(to: bottomRect).composited(over: result)
            }
        }

        context.render(result.cropped(to: full), to: out, bounds: full, colorSpace: colorSpace)
    }
}
