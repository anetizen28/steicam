import SwiftUI
import CoreGraphics

// MARK: - Режимы и настройки

enum CaptureMode: String, CaseIterable, Identifiable {
    case single
    case dual

    var id: String { rawValue }
    var title: String {
        switch self {
        case .single: return "1 Камера 60fps"
        case .dual: return "2 Камеры"
        }
    }
}

enum VideoQuality: String, CaseIterable, Identifiable {
    case hd1080
    case uhd4k

    var id: String { rawValue }
    var title: String { self == .hd1080 ? "1080p" : "4K" }

    /// Размеры формата камеры (ландшафт — так их отдаёт AVCaptureDevice.Format).
    var landscapeWidth: Int32 { self == .hd1080 ? 1920 : 3840 }
    var landscapeHeight: Int32 { self == .hd1080 ? 1080 : 2160 }
}

enum MultiLayout: String, CaseIterable, Identifiable {
    case pip
    case split

    var id: String { rawValue }
    var title: String { self == .pip ? "PiP" : "Сплит" }
}

// MARK: - Геометрия PiP (общая для превью и записи — чтобы картинка совпадала 1:1)

enum PiPCorner: String {
    case topLeading, topTrailing, bottomLeading, bottomTrailing

    var isTop: Bool { self == .topLeading || self == .topTrailing }
    var isLeading: Bool { self == .topLeading || self == .bottomLeading }

    static func make(isTop: Bool, isLeading: Bool) -> PiPCorner {
        switch (isTop, isLeading) {
        case (true, true): return .topLeading
        case (true, false): return .topTrailing
        case (false, true): return .bottomLeading
        case (false, false): return .bottomTrailing
        }
    }
}

enum PiPGeometry {
    /// Диаметр кружка как доля ширины кадра.
    static let widthFraction: CGFloat = 0.38
    static let marginFraction: CGFloat = 0.04
    /// 0.5 от стороны квадрата = идеальный круг.
    static let cornerRadiusFraction: CGFloat = 0.5
    static let borderFraction: CGFloat = 0.02

    /// Квадрат, в который вписан кружок, в системе координат UIKit (начало — левый верх).
    static func rect(in size: CGSize, corner: PiPCorner) -> CGRect {
        let d = size.width * widthFraction
        let m = size.width * marginFraction
        let x = corner.isLeading ? m : size.width - m - d
        let y = corner.isTop ? m : size.height - m - d
        return CGRect(x: x, y: y, width: d, height: d)
    }

    static func nearestCorner(toCenter c: CGPoint, in size: CGSize) -> PiPCorner {
        PiPCorner.make(isTop: c.y < size.height / 2, isLeading: c.x < size.width / 2)
    }
}

struct MultiLayoutState: Equatable {
    var layout: MultiLayout = .pip
    /// false: основная камера — крупная/верхняя, фронтальная — мини/нижняя.
    var isSwapped: Bool = false
    var corner: PiPCorner = .bottomTrailing
}

// MARK: - Прочее

struct EngineStartInfo: Sendable {
    var summary: String
    var hasTorch: Bool
}

enum EngineError: LocalizedError {
    case noCamera
    case noMultiCamFormat
    case multiCamUnsupported
    case hardwareCostExceeded
    case noFrames
    case cannotAdd(String)
    case writer(String)

    var errorDescription: String? {
        switch self {
        case .noCamera: return "Камера недоступна на этом устройстве."
        case .noMultiCamFormat: return "Нет подходящего формата для одновременной записи двух камер."
        case .multiCamUnsupported: return "Это устройство не поддерживает одновременную запись двух камер."
        case .hardwareCostExceeded: return "Две камеры не помещаются в аппаратный бюджет устройства."
        case .noFrames: return "Запись не содержит кадров."
        case .cannotAdd(let what): return "Не удалось добавить в сессию: \(what)."
        case .writer(let text): return "Ошибка записи: \(text)"
        }
    }
}

extension Notification.Name {
    static let singleCameraReconfigured = Notification.Name("SwitchCam60.singleCameraReconfigured")
    /// Строковые имена совпадают с константами AVFoundation (не зависят от переименований в SDK).
    static let captureSessionRuntimeError = Notification.Name("AVCaptureSessionRuntimeErrorNotification")
    static let captureSessionDidStart = Notification.Name("AVCaptureSessionDidStartRunningNotification")
}
