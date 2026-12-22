import RetouchImaging
import SwiftUI
import UIKit

/// 专业相机哑光碳黑 + 暖琥珀视觉规范（Halide + Blackmagic 风格）
internal enum CameraTheme {
    internal static let bodyBackground: Color = Color(red: 0.027, green: 0.031, blue: 0.039)
    internal static let deckBackground: Color = Color(red: 0.047, green: 0.051, blue: 0.067)
    internal static let cardBackground: Color = Color(red: 0.12, green: 0.13, blue: 0.155)
    internal static let amberAccent: Color = Color(red: 0.96, green: 0.65, blue: 0.14)
    internal static let levelGreen: Color = Color(red: 0.20, green: 0.84, blue: 0.36)
    internal static let alertRed: Color = Color(red: 1.0, green: 0.27, blue: 0.23)
    internal static let subtleStroke: Color = Color.white.opacity(0.12)
    internal static let secondaryText: Color = Color.white.opacity(0.62)
    internal static let surfaceFill: Color = Color.white.opacity(0.075)
    internal static let surfaceStrong: Color = Color.white.opacity(0.13)
    internal static let amberSurface: Color = Color(red: 0.96, green: 0.65, blue: 0.14).opacity(0.16)
    internal static let glassBackground: Color = Color(red: 0.055, green: 0.060, blue: 0.078).opacity(0.90)

    internal static func lightTick() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    internal static func detentTick() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

/// 取景器实时三通道 RGB + 亮度紧凑直方图（76×26，右侧 2.5pt 红色高光溢出警示条）
internal struct LiveHistogramMiniView: View {
    internal let histogram: Histogram
    internal let clippedRatio: Float

    internal init(histogram: Histogram, clippedRatio: Float) {
        self.histogram = histogram
        self.clippedRatio = clippedRatio
    }

    private var isClipping: Bool {
        clippedRatio > 0.005
    }

    internal var body: some View {
        ZStack(alignment: .trailing) {
            Canvas { context, size in
                let bins = max(histogram.bins, 2)
                let drawWidth = isClipping ? max(size.width - 3.0, 1.0) : size.width
                let drawSize = CGSize(width: drawWidth, height: size.height)

                let redFill = Self.channelFillPath(values: histogram.shared.red, bins: bins, size: drawSize)
                let greenFill = Self.channelFillPath(values: histogram.shared.green, bins: bins, size: drawSize)
                let blueFill = Self.channelFillPath(values: histogram.shared.blue, bins: bins, size: drawSize)

                context.fill(redFill, with: .color(Color.red.opacity(0.32)))
                context.fill(greenFill, with: .color(Color.green.opacity(0.30)))
                context.fill(blueFill, with: .color(Color.blue.opacity(0.35)))

                context.stroke(
                    Self.channelCurvePath(values: histogram.shared.red, bins: bins, size: drawSize),
                    with: .color(Color.red.opacity(0.75)),
                    lineWidth: 0.75
                )
                context.stroke(
                    Self.channelCurvePath(values: histogram.shared.green, bins: bins, size: drawSize),
                    with: .color(Color.green.opacity(0.75)),
                    lineWidth: 0.75
                )
                context.stroke(
                    Self.channelCurvePath(values: histogram.shared.blue, bins: bins, size: drawSize),
                    with: .color(Color.blue.opacity(0.80)),
                    lineWidth: 0.75
                )
                context.stroke(
                    Self.channelCurvePath(values: histogram.luminance, bins: bins, size: drawSize),
                    with: .color(Color.white.opacity(0.92)),
                    lineWidth: 1.05
                )
            }

            if isClipping {
                Rectangle()
                    .fill(CameraTheme.alertRed)
                    .frame(width: 2.5)
            }
        }
        .frame(width: 76, height: 26)
        .background(CameraTheme.glassBackground)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(isClipping ? CameraTheme.alertRed.opacity(0.75) : CameraTheme.subtleStroke, lineWidth: 0.8)
        )
    }

    private static func channelFillPath(values: [Float], bins: Int, size: CGSize) -> Path {
        var path = Path()
        guard values.count == bins else { return path }
        let stepX = size.width / CGFloat(bins - 1)
        let usableHeight = max(size.height - 2.5, 1.0)
        path.move(to: CGPoint(x: 0, y: size.height))
        for i in 0..<bins {
            let clamped = CGFloat(min(max(values[i], 0), 1))
            path.addLine(to: CGPoint(x: CGFloat(i) * stepX, y: size.height - clamped * usableHeight))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        return path
    }

    private static func channelCurvePath(values: [Float], bins: Int, size: CGSize) -> Path {
        var path = Path()
        guard values.count == bins else { return path }
        let stepX = size.width / CGFloat(bins - 1)
        let usableHeight = max(size.height - 2.5, 1.0)
        for i in 0..<bins {
            let clamped = CGFloat(min(max(values[i], 0), 1))
            let pt = CGPoint(x: CGFloat(i) * stepX, y: size.height - clamped * usableHeight)
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        return path
    }
}
