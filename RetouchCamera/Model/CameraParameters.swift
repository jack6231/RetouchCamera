import CoreGraphics
import Foundation

/// 五大核心拍摄模式
public enum CaptureMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case single
    case longExposure
    case exposureBracket
    case focusBracket
    case pixelShift

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .single: return "单帧 PRO"
        case .longExposure: return "长曝光"
        case .exposureBracket: return "曝光包围"
        case .focusBracket: return "对焦包围"
        case .pixelShift: return "像素位移"
        }
    }

    public var shortTag: String {
        switch self {
        case .single: return "PRO"
        case .longExposure: return "LONG-EXP"
        case .exposureBracket: return "AEB-HDR"
        case .focusBracket: return "FOCUS-BKT"
        case .pixelShift: return "PIXEL-SHIFT"
        }
    }

    public var iconName: String {
        switch self {
        case .single: return "camera.aperture"
        case .longExposure: return "timer"
        case .exposureBracket: return "plusminus.circle"
        case .focusBracket: return "square.stack.3d.forward.dottedline"
        case .pixelShift: return "squareshape.split.2x2.dotted"
        }
    }
}

/// 曝光程序档位
public enum ExposureProgram: String, CaseIterable, Identifiable, Sendable, Codable {
    case auto
    case isoPriority
    case shutterPriority
    case manual

    public var id: String { rawValue }

    public var badge: String {
        switch self {
        case .auto: return "P"
        case .isoPriority: return "ISO优先"
        case .shutterPriority: return "S"
        case .manual: return "M"
        }
    }

    public var controlsISO: Bool {
        self == .isoPriority || self == .manual
    }

    public var controlsShutter: Bool {
        self == .shutterPriority || self == .manual
    }

    public var usesExposureBias: Bool {
        self != .manual
    }
}

/// 数字底片保存格式（全部保持零机内风格化，专供 RetouchStudio 精修）
public enum NegativeFormat: String, CaseIterable, Identifiable, Sendable, Codable {
    case pureBayerRAW
    case appleProRAW
    case linearTIFF16

    public var id: String { rawValue }

    public var badge: String {
        switch self {
        case .pureBayerRAW: return "BAYER DNG"
        case .appleProRAW: return "ProRAW 48"
        case .linearTIFF16: return "16-BIT TIFF"
        }
    }

    public var subtitle: String {
        switch self {
        case .pureBayerRAW: return "12MP 纯传感器拜耳原始数据（零锐化/零涂抹）"
        case .appleProRAW: return "48MP 高像素线性 DNG（需 Pro 机型支持）"
        case .linearTIFF16: return "16 位无损 Deflate TIFF（与 RS / LR 直通）"
        }
    }
}

/// 物理光学焦段（锁定原生光学/传感器中心直出，拒绝有损数码变焦插值）
public enum OpticalLens: String, CaseIterable, Identifiable, Sendable, Codable {
    case ultraWide13
    case wide24
    case sensorCrop48
    case tele120

    public var id: String { rawValue }

    public var focalLengthMM: Int {
        switch self {
        case .ultraWide13: return 13
        case .wide24: return 24
        case .sensorCrop48: return 48
        case .tele120: return 120
        }
    }

    public var displayTitle: String {
        "\(focalLengthMM)mm"
    }

    public var zoomLabel: String {
        switch self {
        case .ultraWide13: return "0.5×"
        case .wide24: return "1×"
        case .sensorCrop48: return "2×"
        case .tele120: return "5×"
        }
    }

    public var nominalFNumber: Float {
        switch self {
        case .ultraWide13: return 2.2
        case .wide24: return 1.78
        case .sensorCrop48: return 1.78
        case .tele120: return 2.8
        }
    }
}

/// 旁轴式无损取景参考框线（不裁切底片像素，仅叠加取景框并写入 XMP 提示）
public enum FramelineGuide: String, CaseIterable, Identifiable, Sendable, Codable {
    case none
    case mm28
    case mm35
    case mm50
    case mm85
    case xpan65x24

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: return "无框线"
        case .mm28: return "28mm 框"
        case .mm35: return "35mm 框"
        case .mm50: return "50mm 框"
        case .mm85: return "85mm 框"
        case .xpan65x24: return "XPAN 65:24"
        }
    }

    /// 在当前物理镜头视野内的归一化框线区域（0...1），nil 表示不显示或当前镜头焦段已超过参考框线
    public func normalizedRect(for lens: OpticalLens) -> CGRect? {
        switch self {
        case .none:
            return nil
        case .xpan65x24:
            // 竖屏 3:4 画幅中嵌 24:65 或横构图 65:24 宽画幅取景框（默认按横向 65:24 宽银幕比例）
            let heightRatio: CGFloat = (3.0 / 4.0) * (24.0 / 65.0) / (3.0 / 4.0)
            let clampedH = min(max(heightRatio, 0.28), 0.9)
            return CGRect(x: 0.04, y: (1.0 - clampedH) * 0.5, width: 0.92, height: clampedH)
        case .mm28, .mm35, .mm50, .mm85:
            let targetMM: CGFloat
            switch self {
            case .mm28: targetMM = 28
            case .mm35: targetMM = 35
            case .mm50: targetMM = 50
            case .mm85: targetMM = 85
            default: return nil
            }
            let baseMM = CGFloat(lens.focalLengthMM)
            guard targetMM > baseMM else { return nil }
            let scale = baseMM / targetMM
            return CGRect(
                x: (1.0 - scale) * 0.5,
                y: (1.0 - scale) * 0.5,
                width: scale,
                height: scale
            )
        }
    }
}

/// 电子 ND 减光镜（替代物理小光圈实现白天慢门堆栈）
public enum ElectronicND: Int, CaseIterable, Identifiable, Sendable, Codable {
    case off = 0
    case nd4 = 2
    case nd8 = 3
    case nd16 = 4
    case nd64 = 6
    case nd256 = 8
    case nd1024 = 10

    public var id: Int { rawValue }

    public var stops: Int { rawValue }

    public var factor: Int { 1 << rawValue }

    public var title: String {
        switch self {
        case .off: return "ND 关"
        case .nd4: return "ND4 (2档)"
        case .nd8: return "ND8 (3档)"
        case .nd16: return "ND16 (4档)"
        case .nd64: return "ND64 (6档)"
        case .nd256: return "ND256 (8档)"
        case .nd1024: return "ND1024 (10档)"
        }
    }

    public var shortBadge: String {
        self == .off ? "ND OFF" : "ND\(factor)"
    }
}

/// 光圈与景深控制（诚实展示物理光圈，提供电子 ND 减光 + Depth 深度图附属采集，不在原片像素焊死假虚化）
public struct ApertureSettings: Equatable, Sendable, Codable {
    public static let standardFStops: [Float] = [1.4, 1.8, 2.0, 2.8, 4.0, 5.6, 8.0, 11.0, 16.0]

    public var electronicND: ElectronicND
    public var captureDepthSidecar: Bool
    /// 虚拟目标光圈（记录进 XMP 并在取景器提示景深模拟量，不破坏原片像素）
    public var targetVirtualFStop: Float

    public init(
        electronicND: ElectronicND = .off,
        captureDepthSidecar: Bool = false,
        targetVirtualFStop: Float = 2.8
    ) {
        self.electronicND = electronicND
        self.captureDepthSidecar = captureDepthSidecar
        self.targetVirtualFStop = targetVirtualFStop
    }
}

/// 长曝光堆栈合成算法
public enum LongExposureStackMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case silkyWaterMean
    case lightTrailsMax
    case crowdRemovalMedian

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .silkyWaterMean: return "丝滑流水 (均值ND)"
        case .lightTrailsMax: return "车轨星轨 (高光)"
        case .crowdRemovalMedian: return "慢门去路人 (中值)"
        }
    }
}

/// 长曝光参数
public struct LongExposureSettings: Equatable, Sendable, Codable {
    public static let presetDurations: [Double] = [1, 2, 4, 8, 15, 30, 60]

    public var stackMode: LongExposureStackMode
    public var durationSeconds: Double
    public var isLiveBulb: Bool

    public init(
        stackMode: LongExposureStackMode = .silkyWaterMean,
        durationSeconds: Double = 4.0,
        isLiveBulb: Bool = false
    ) {
        self.stackMode = stackMode
        self.durationSeconds = durationSeconds
        self.isLiveBulb = isLiveBulb
    }
}

/// 多帧包围交付模式
public enum BracketDeliveryMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case merge16BitTIFF
    case rawSequenceFolder

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .merge16BitTIFF: return "机内合成 16-bit TIFF"
        case .rawSequenceFolder: return "保留原始底片序列"
        }
    }
}

/// 曝光包围（AEB）参数
public struct ExposureBracketSettings: Equatable, Sendable, Codable {
    public static let supportedCounts: [Int] = [3, 5, 7]
    public static let supportedSteps: [Float] = [0.7, 1.0, 1.5, 2.0, 3.0]

    public var frameCount: Int
    public var stepEV: Float
    public var delivery: BracketDeliveryMode

    public init(
        frameCount: Int = 3,
        stepEV: Float = 2.0,
        delivery: BracketDeliveryMode = .merge16BitTIFF
    ) {
        self.frameCount = frameCount
        self.stepEV = stepEV
        self.delivery = delivery
    }

    /// 生成对称的 EV 偏移序列（从欠曝保高光 → 正常 → 过曝提暗部）
    public func evOffsets(centerBias: Float = 0) -> [Float] {
        let validCount = Self.supportedCounts.contains(frameCount) ? frameCount : 3
        let half = validCount / 2
        return (-half...half).map { index in
            centerBias + Float(index) * stepEV
        }
    }
}

/// 对焦包围步进重叠密度
public enum FocusStepDensity: String, CaseIterable, Identifiable, Sendable, Codable {
    case fine
    case standard
    case fast

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fine: return "精细 (高重叠)"
        case .standard: return "标准"
        case .fast: return "快速"
        }
    }

    /// 基础景深步幅系数（越小采样越密）
    public var stepScale: Float {
        switch self {
        case .fine: return 0.65
        case .standard: return 1.0
        case .fast: return 1.55
        }
    }
}

/// 对焦包围（Focus Bracketing）参数
public struct FocusBracketSettings: Equatable, Sendable, Codable {
    public var nearLensPosition: Float
    public var farLensPosition: Float
    public var density: FocusStepDensity
    public var compensateBreathing: Bool
    public var delivery: BracketDeliveryMode

    public init(
        nearLensPosition: Float = 0.15,
        farLensPosition: Float = 0.85,
        density: FocusStepDensity = .standard,
        compensateBreathing: Bool = true,
        delivery: BracketDeliveryMode = .merge16BitTIFF
    ) {
        self.nearLensPosition = min(max(nearLensPosition, 0), 1)
        self.farLensPosition = min(max(farLensPosition, 0), 1)
        self.density = density
        self.compensateBreathing = compensateBreathing
        self.delivery = delivery
    }
}

/// 像素位移输出规格
public enum PixelShiftOutputScale: String, CaseIterable, Identifiable, Sendable, Codable {
    case trueColor1x
    case superRes2x

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .trueColor1x: return "1× 真彩免伪色"
        case .superRes2x: return "2× 超分 (4倍像素)"
        }
    }

    public var scaleFactor: Int {
        self == .superRes2x ? 2 : 1
    }
}

/// 像素位移（Pixel Shift）参数
public struct PixelShiftSettings: Equatable, Sendable, Codable {
    public static let supportedCounts: [Int] = [8, 12, 16]

    public var frameCount: Int
    public var outputScale: PixelShiftOutputScale
    public var deghostingEnabled: Bool

    public init(
        frameCount: Int = 8,
        outputScale: PixelShiftOutputScale = .superRes2x,
        deghostingEnabled: Bool = true
    ) {
        self.frameCount = frameCount
        self.outputScale = outputScale
        self.deghostingEnabled = deghostingEnabled
    }
}

/// 快门防震触发方式
public enum ShutterTriggerMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case immediate
    case gyroStable
    case timer3s
    case timer10s

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .immediate: return "即按即拍"
        case .gyroStable: return "陀螺仪稳态"
        case .timer3s: return "3秒延时"
        case .timer10s: return "10秒延时"
        }
    }

    public var shortBadge: String {
        switch self {
        case .immediate: return "即拍"
        case .gyroStable: return "稳态触发"
        case .timer3s: return "3s"
        case .timer10s: return "10s"
        }
    }

    public var iconName: String {
        switch self {
        case .immediate: return "bolt.fill"
        case .gyroStable: return "gyroscope"
        case .timer3s, .timer10s: return "timer"
        }
    }
}

/// 白平衡控制
public struct WhiteBalanceSettings: Equatable, Sendable, Codable {
    public var isManual: Bool
    public var kelvin: Float
    public var tint: Float

    public init(isManual: Bool = false, kelvin: Float = 5500, tint: Float = 0) {
        self.isManual = isManual
        self.kelvin = min(max(kelvin, 2200), 10000)
        self.tint = min(max(tint, -150), 150)
    }
}

/// 标准摄影刻度与格式化工具
public enum ExposureScale {
    public static let isoStops: [Float] = [
        25, 32, 40, 50, 64, 80, 100, 125, 160, 200,
        250, 320, 400, 500, 640, 800, 1000, 1250, 1600,
        2000, 2500, 3200, 4000, 5000, 6400
    ]

    public static let shutterStopsSeconds: [Double] = [
        1.0 / 8000.0, 1.0 / 6400.0, 1.0 / 4000.0, 1.0 / 3200.0,
        1.0 / 2000.0, 1.0 / 1600.0, 1.0 / 1000.0, 1.0 / 800.0,
        1.0 / 500.0, 1.0 / 400.0, 1.0 / 250.0, 1.0 / 200.0,
        1.0 / 125.0, 1.0 / 100.0, 1.0 / 60.0, 1.0 / 50.0,
        1.0 / 30.0, 1.0 / 20.0, 1.0 / 15.0, 1.0 / 10.0,
        1.0 / 8.0, 1.0 / 4.0, 0.5, 1.0
    ]

    public static func formatShutter(_ seconds: Double) -> String {
        guard seconds > 0 else { return "1/250" }
        if seconds >= 0.45 {
            if abs(seconds.rounded() - seconds) < 0.05 {
                return "\(Int(seconds.rounded()))\""
            }
            return String(format: "%.1f\"", seconds)
        }
        let denominator = Int((1.0 / seconds).rounded())
        return "1/\(max(denominator, 1))"
    }

    public static func formatISO(_ iso: Float) -> String {
        "ISO \(Int(iso.rounded()))"
    }

    public static func formatEV(_ ev: Float) -> String {
        if abs(ev) < 0.05 { return "±0.0 EV" }
        return String(format: "%+.1f EV", ev)
    }

    public static func formatFStop(_ fNumber: Float) -> String {
        if abs(fNumber.rounded() - fNumber) < 0.05 {
            return "f/\(Int(fNumber.rounded()))"
        }
        return String(format: "f/%.2g", fNumber)
    }
}
