import CoreGraphics
import CoreImage
import Foundation
import simd

/// 模拟器光学传感器仿真源（真机无摄像头权限或 iOS Simulator 下自动启用）
/// 真实响应焦段视角、ISO/快门/EV/ND 曝光量、色温/色调白平衡、以及 `lensPosition` 远近景深切换（使峰值对焦、对焦包围合成、长曝光 Live Bulb 与像素位移超分在模拟器上也可完整闭环验证）。
internal enum SimulatorSensorScene {
    private static let ciContext: CIContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let sRGB: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    internal struct RenderRequest: Sendable {
        internal var width: Int
        internal var height: Int
        internal var lens: OpticalLens
        internal var iso: Float
        internal var shutterSeconds: Double
        internal var evBias: Float
        internal var ndStops: Int
        internal var kelvin: Float
        internal var tint: Float
        internal var lensPosition: Float
        internal var timePhase: Double
        internal var subpixelJitter: SIMD2<Float>

        internal init(
            width: Int = 720,
            height: Int = 960,
            lens: OpticalLens = .wide24,
            iso: Float = 100,
            shutterSeconds: Double = 1.0 / 125.0,
            evBias: Float = 0,
            ndStops: Int = 0,
            kelvin: Float = 5500,
            tint: Float = 0,
            lensPosition: Float = 0.55,
            timePhase: Double = 0,
            subpixelJitter: SIMD2<Float> = .zero
        ) {
            self.width = width
            self.height = height
            self.lens = lens
            self.iso = iso
            self.shutterSeconds = shutterSeconds
            self.evBias = evBias
            self.ndStops = ndStops
            self.kelvin = kelvin
            self.tint = tint
            self.lensPosition = lensPosition
            self.timePhase = timePhase
            self.subpixelJitter = subpixelJitter
        }
    }

    internal static func render(_ req: RenderRequest) -> CGImage? {
        let w = req.width
        let h = req.height
        guard let bgLayer = drawLayer(width: w, height: h, kind: .background, req: req),
              let midLayer = drawLayer(width: w, height: h, kind: .midground, req: req),
              let fgLayer = drawLayer(width: w, height: h, kind: .foreground, req: req) else {
            return nil
        }

        // 按 lensPosition (0.0 近焦 → 0.55 中景 → 1.0 无穷远) 计算三层弥散圆模糊半径
        let bgBlur = CGFloat(abs(req.lensPosition - 0.92) * 9.5)
        let midBlur = CGFloat(abs(req.lensPosition - 0.52) * 8.0)
        let fgBlur = CGFloat(abs(req.lensPosition - 0.16) * 11.0)

        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        var composed = blur(CIImage(cgImage: bgLayer), radius: bgBlur, extent: extent)
        let midCI = blurAlpha(CIImage(cgImage: midLayer), radius: midBlur, extent: extent)
        let fgCI = blurAlpha(CIImage(cgImage: fgLayer), radius: fgBlur, extent: extent)
        composed = midCI.composited(over: composed)
        composed = fgCI.composited(over: composed)

        // 曝光增益：基准 ISO 100, 1/125s = EV 0
        let baseExposure = 100.0 * (1.0 / 125.0)
        let actualExposure = Double(req.iso) * req.shutterSeconds / Double(1 << min(req.ndStops, 10))
        let exposureStops = log2(max(actualExposure / baseExposure, 1e-4)) + Double(req.evBias)
        if abs(exposureStops) > 0.02,
           let expFilter = CIFilter(name: "CIExposureAdjust", parameters: [
               kCIInputImageKey: composed,
               kCIInputEVKey: min(max(exposureStops * 0.65, -4.5), 4.5)
           ]),
           let out = expFilter.outputImage {
            composed = out
        }

        // 白平衡色温/色调响应
        if abs(req.kelvin - 5500) > 60 || abs(req.tint) > 3,
           let wbFilter = CIFilter(name: "CITemperatureAndTint", parameters: [
               kCIInputImageKey: composed,
               "inputNeutral": CIVector(x: 5500, y: 0),
               "inputTargetNeutral": CIVector(x: CGFloat(req.kelvin), y: CGFloat(req.tint))
           ]),
           let out = wbFilter.outputImage {
            composed = out
        }

        return ciContext.createCGImage(composed.cropped(to: extent), from: extent, format: .RGBA8, colorSpace: sRGB)
    }

    private enum LayerKind {
        case background
        case midground
        case foreground
    }

    private static func blur(_ image: CIImage, radius: CGFloat, extent: CGRect) -> CIImage {
        guard radius > 0.45 else { return image }
        return image.clampedToExtent().applyingGaussianBlur(sigma: Double(radius)).cropped(to: extent)
    }

    private static func blurAlpha(_ image: CIImage, radius: CGFloat, extent: CGRect) -> CIImage {
        guard radius > 0.45 else { return image }
        return image.applyingGaussianBlur(sigma: Double(radius)).cropped(to: extent)
    }

    private static func drawLayer(width: Int, height: Int, kind: LayerKind, req: RenderRequest) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let w = CGFloat(width)
        let h = CGFloat(height)
        let zoomScale: CGFloat
        switch req.lens {
        case .ultraWide13: zoomScale = 0.76
        case .wide24: zoomScale = 1.0
        case .sensorCrop48: zoomScale = 1.38
        case .tele120: zoomScale = 1.85
        }

        ctx.translateBy(x: w * 0.5 + CGFloat(req.subpixelJitter.x), y: h * 0.5 + CGFloat(req.subpixelJitter.y))
        ctx.scaleBy(x: zoomScale, y: zoomScale)
        ctx.translateBy(x: -w * 0.5, y: -h * 0.5)

        switch kind {
        case .background:
            // 暮色天空渐变 + 远山建筑轮廓 + 流动车轨/瀑布高光（用于验证长曝光堆栈与 RAW 斑马纹）
            let sky = CGGradient(
                colorsSpace: sRGB,
                colors: [
                    CGColor(srgbRed: 0.08, green: 0.13, blue: 0.24, alpha: 1),
                    CGColor(srgbRed: 0.20, green: 0.28, blue: 0.42, alpha: 1),
                    CGColor(srgbRed: 0.72, green: 0.48, blue: 0.34, alpha: 1)
                ] as CFArray,
                locations: [0, 0.56, 1]
            )!
            ctx.drawLinearGradient(sky, start: CGPoint(x: w * 0.5, y: h), end: CGPoint(x: w * 0.5, y: h * 0.32), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

            // 太阳高光圆盘
            ctx.setFillColor(CGColor(srgbRed: 0.99, green: 0.92, blue: 0.76, alpha: 0.95))
            ctx.fillEllipse(in: CGRect(x: w * 0.68, y: h * 0.66, width: w * 0.13, height: w * 0.13))

            // 远景建筑天际线（高频窗格线供 1.0 远焦峰值检测与超分测试）
            ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.14, blue: 0.20, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h * 0.38))
            let towers: [(CGFloat, CGFloat, CGFloat)] = [(0.10, 0.14, 0.58), (0.27, 0.16, 0.66), (0.48, 0.15, 0.54), (0.76, 0.14, 0.60)]
            for (tx, tw, th) in towers {
                let rect = CGRect(x: w * tx, y: h * 0.34, width: w * tw, height: h * (th - 0.34))
                ctx.setFillColor(CGColor(srgbRed: 0.14, green: 0.17, blue: 0.24, alpha: 1))
                ctx.fill(rect)
                ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.78, blue: 0.46, alpha: 0.75))
                for r in stride(from: rect.minY + 10, to: rect.maxY - 12, by: 14) {
                    for c in stride(from: rect.minX + 8, to: rect.maxX - 10, by: 12) {
                        ctx.fill(CGRect(x: c, y: r, width: 5, height: 7))
                    }
                }
            }

            // 动态流动光轨与水面波光（随 timePhase 位移，长曝光堆栈后拉成丝滑光带）
            let phase = CGFloat(req.timePhase.truncatingRemainder(dividingBy: 1.0))
            for i in 0..<7 {
                let offset = ((CGFloat(i) / 7.0) + phase).truncatingRemainder(dividingBy: 1.0)
                let lx = w * (0.08 + offset * 0.84)
                let ly = h * (0.25 + sin(offset * .pi * 2) * 0.02)
                ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.45, blue: 0.22, alpha: 0.92))
                ctx.fillEllipse(in: CGRect(x: lx, y: ly, width: 26, height: 8))
            }

        case .midground:
            // 中景人像剪影/雕塑（聚焦于 lensPosition ≈ 0.52）
            let cx = w * 0.48
            let cy = h * 0.44
            ctx.setFillColor(CGColor(srgbRed: 0.24, green: 0.26, blue: 0.31, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: cx - w * 0.16, y: h * 0.08, width: w * 0.32, height: h * 0.28))
            ctx.setFillColor(CGColor(srgbRed: 0.84, green: 0.70, blue: 0.58, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: cx - w * 0.09, y: cy - w * 0.11, width: w * 0.18, height: w * 0.22))
            // 高对比几何格纹领口（供峰值对焦清晰可见）
            ctx.setStrokeColor(CGColor(srgbRed: 0.92, green: 0.94, blue: 0.98, alpha: 0.9))
            ctx.setLineWidth(2.5)
            for k in -3...3 {
                ctx.move(to: CGPoint(x: cx + CGFloat(k) * 10, y: h * 0.22))
                ctx.addLine(to: CGPoint(x: cx + CGFloat(k) * 14, y: h * 0.33))
                ctx.strokePath()
            }

        case .foreground:
            // 近景精密表盘/镜头刻度标靶（聚焦于 lensPosition ≈ 0.16，供近焦峰值与对焦包围前景测试）
            let dialCenter = CGPoint(x: w * 0.24, y: h * 0.20)
            let radius = w * 0.13
            ctx.setFillColor(CGColor(srgbRed: 0.10, green: 0.12, blue: 0.16, alpha: 0.96))
            ctx.fillEllipse(in: CGRect(x: dialCenter.x - radius, y: dialCenter.y - radius, width: radius * 2, height: radius * 2))
            ctx.setStrokeColor(CGColor(srgbRed: 0.95, green: 0.68, blue: 0.20, alpha: 1))
            ctx.setLineWidth(3)
            ctx.strokeEllipse(in: CGRect(x: dialCenter.x - radius, y: dialCenter.y - radius, width: radius * 2, height: radius * 2))
            for tick in 0..<24 {
                let a = CGFloat(tick) * (.pi * 2 / 24)
                let r1 = (tick % 3 == 0) ? radius * 0.72 : radius * 0.82
                ctx.setStrokeColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.98, alpha: 0.95))
                ctx.setLineWidth(tick % 3 == 0 ? 2.5 : 1.5)
                ctx.move(to: CGPoint(x: dialCenter.x + cos(a) * r1, y: dialCenter.y + sin(a) * r1))
                ctx.addLine(to: CGPoint(x: dialCenter.x + cos(a) * radius * 0.93, y: dialCenter.y + sin(a) * radius * 0.93))
                ctx.strokePath()
            }
        }

        return ctx.makeImage()
    }
}
