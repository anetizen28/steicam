import CoreImage
import CoreVideo
import CoreGraphics

/// Склеивает два кадра в один буфер 1080x1920 (GPU, Core Image).
/// Используется только из одной очереди — потокобезопасность не требуется.
final class MultiCamCompositor {
    let outputSize: CGSize
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private var cachedMaskSize: CGSize = .zero
    private var cachedMask: CIImage?
    private var cachedRing: CIImage?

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
            if let secondary {
                // UIKit-координаты (верх-лево) -> координаты Core Image (низ-лево)
                let ui = PiPGeometry.rect(in: outputSize, corner: state.corner)
                let rect = CGRect(x: ui.minX, y: height - ui.maxY, width: ui.width, height: ui.height)
                let mini = CIImage(cvPixelBuffer: secondary).aspectFilled(to: rect)
                let (mask, ring) = masks(for: rect)
                let rounded = mini.applyingFilter("CISourceInCompositing",
                                                  parameters: [kCIInputBackgroundImageKey: mask])
                result = ring.composited(over: rounded.composited(over: result))
            }
        case .split:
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

    // Круглая маска («кружок» как в Telegram) и тонкая белая рамка (одинаковые доли, что и в превью).
    private func masks(for rect: CGRect) -> (CIImage, CIImage) {
        if let mask = cachedMask, let ring = cachedRing, cachedMaskSize == rect.size {
            let t = CGAffineTransform(translationX: rect.minX, y: rect.minY)
            return (mask.transformed(by: t), ring.transformed(by: t))
        }
        let w = max(1, Int(rect.width.rounded()))
        let h = max(1, Int(rect.height.rounded()))
        let radius = min(rect.width * PiPGeometry.cornerRadiusFraction, CGFloat(min(w, h)) / 2)
        let border = rect.width * PiPGeometry.borderFraction
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)

        var maskImage = CIImage.empty()
        if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info) {
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.fillPath()
            if let cg = ctx.makeImage() { maskImage = CIImage(cgImage: cg) }
        }

        var ringImage = CIImage.empty()
        if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info) {
            let inset = border / 2
            let r = bounds.insetBy(dx: inset, dy: inset)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.9))
            ctx.setLineWidth(border)
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: max(0, radius - inset), cornerHeight: max(0, radius - inset), transform: nil))
            ctx.strokePath()
            if let cg = ctx.makeImage() { ringImage = CIImage(cgImage: cg) }
        }

        cachedMaskSize = rect.size
        cachedMask = maskImage
        cachedRing = ringImage
        let t = CGAffineTransform(translationX: rect.minX, y: rect.minY)
        return (maskImage.transformed(by: t), ringImage.transformed(by: t))
    }
}
