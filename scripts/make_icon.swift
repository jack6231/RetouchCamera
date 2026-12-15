// 生成 RetouchCamera App 图标：swift scripts/make_icon.swift
// 深色阳极氧化金属底 + 精密光学镜筒刻度环 + 6 叶片光圈 + 琥珀红对焦标点
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

private let size: CGFloat = 1024
private let space = CGColorSpace(name: CGColorSpace.sRGB)!

private func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

private func renderIcon() -> CGImage {
    let ctx = CGContext(
        data: nil,
        width: Int(size),
        height: Int(size),
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!

    let bg = CGGradient(
        colorsSpace: space,
        colors: [color(0x1E2026), color(0x101115), color(0x090A0D)] as CFArray,
        locations: [0, 0.55, 1]
    )!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 160, y: 960), end: CGPoint(x: 864, y: 64), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    let center = CGPoint(x: 512, y: 512)

    // 外层镜头金属卡口环
    ctx.saveGState()
    ctx.setStrokeColor(color(0x3A3E4A))
    ctx.setLineWidth(28)
    ctx.addEllipse(in: CGRect(x: center.x - 350, y: center.y - 350, width: 700, height: 700))
    ctx.strokePath()
    ctx.restoreGState()

    // 镜筒对焦距离刻度线
    for i in 0..<36 {
        let angle = CGFloat(i) * (.pi * 2 / 36)
        let isMajor = i % 3 == 0
        let rInner: CGFloat = isMajor ? 298 : 310
        let rOuter: CGFloat = 326
        ctx.setStrokeColor(isMajor ? color(0xF5A623, 0.85) : color(0x8E93A4, 0.45))
        ctx.setLineWidth(isMajor ? 6 : 3)
        ctx.move(to: CGPoint(x: center.x + cos(angle) * rInner, y: center.y + sin(angle) * rInner))
        ctx.addLine(to: CGPoint(x: center.x + cos(angle) * rOuter, y: center.y + sin(angle) * rOuter))
        ctx.strokePath()
    }

    // 主光学玻璃暗蓝紫镀膜底
    let glass = CGGradient(
        colorsSpace: space,
        colors: [color(0x1B2838), color(0x0B101B), color(0x171126)] as CFArray,
        locations: [0, 0.6, 1]
    )!
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - 266, y: center.y - 266, width: 532, height: 532))
    ctx.clip()
    ctx.drawRadialGradient(glass, startCenter: CGPoint(x: 420, y: 610), startRadius: 20, endCenter: center, endRadius: 280, options: [.drawsAfterEndLocation])
    ctx.restoreGState()

    // 白色镜头主圆环（呼应 RetouchStudio 家族圆环语言）
    ctx.setStrokeColor(color(0xF2F4F8, 0.94))
    ctx.setLineWidth(30)
    ctx.addEllipse(in: CGRect(x: center.x - 266, y: center.y - 266, width: 532, height: 532))
    ctx.strokePath()

    // 6 片精密光圈叶片线条
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - 240, y: center.y - 240, width: 480, height: 480))
    ctx.clip()
    ctx.setStrokeColor(color(0xFFFFFF, 0.24))
    ctx.setLineWidth(6)
    for i in 0..<6 {
        let a = CGFloat(i) * (.pi / 3) + 0.22
        let p1 = CGPoint(x: center.x + cos(a) * 110, y: center.y + sin(a) * 110)
        let p2 = CGPoint(x: center.x + cos(a + 1.15) * 250, y: center.y + sin(a + 1.15) * 250)
        ctx.move(to: p1)
        ctx.addLine(to: p2)
        ctx.strokePath()
    }
    ctx.restoreGState()

    // 镀膜弧形反光
    ctx.setStrokeColor(color(0x7CC4FF, 0.48))
    ctx.setLineWidth(20)
    ctx.setLineCap(.round)
    ctx.addArc(center: center, radius: 170, startAngle: .pi * 0.62, endAngle: .pi * 0.94, clockwise: false)
    ctx.strokePath()

    // 右上卡口红橙色机械定位点
    let dot = CGPoint(x: 785, y: 785)
    ctx.setFillColor(color(0xFF453A))
    ctx.fillEllipse(in: CGRect(x: dot.x - 24, y: dot.y - 24, width: 48, height: 48))

    return ctx.makeImage()!
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let output = root.appendingPathComponent("RetouchCamera/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fatalError("无法写入 \(output.path)")
}
CGImageDestinationAddImage(destination, renderIcon(), nil)
print(CGImageDestinationFinalize(destination) ? "已生成 \(output.path)" : "写入失败")
