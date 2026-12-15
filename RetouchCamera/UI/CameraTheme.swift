import RetouchImaging
import SwiftUI
import UIKit

/// 专业相机暗色阳极氧化机身视觉规范
internal enum CameraTheme {
    internal static let bodyBackground: Color = Color(red: 0.04, green: 0.045, blue: 0.055)
    internal static let deckBackground: Color = Color(red: 0.075, green: 0.082, blue: 0.098)
    internal static let cardBackground: Color = Color(red: 0.12, green: 0.13, blue: 0.155)
    internal static let amberAccent: Color = Color(red: 0.96, green: 0.65, blue: 0.14)
    internal static let levelGreen: Color = Color(red: 0.20, green: 0.84, blue: 0.36)
    internal static let alertRed: Color = Color(red: 1.0, green: 0.27, blue: 0.23)
    internal static let subtleStroke: Color = Color.white.opacity(0.12)
    internal static let secondaryText: Color = Color.white.opacity(0.62)

    internal static func lightTick() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}

/// 取景器右上角实时三通道 RGB + 亮度迷你直方图（复用 RetouchImaging.Histogram）
internal struct LiveHistogramMiniView: View {
    internal let histogram: Histogram
    internal let clippedRatio: Float

    internal init(histogram: Histogram, clippedRatio: Float) {
        self.histogram = histogram
        self.clippedRatio = clippedRatio
    }

    internal var body: some View {
        ZStack(alignment: .topTrailing) {
            Canvas { context, size in
                let bins = max(histogram.bins, 2)
                let stepX = size.width / CGFloat(bins - 1)

                func channelPath(_ values: [Float]) -> Path {
                    var path = Path()
                    guard values.count == bins else { return path }
                    path.move(to: CGPoint(x: 0, y: size.height))
                    for i in 0..<bins {
                        let h = CGFloat(min(max(values[i], 0), 1)) * (size.height - 3)
                        path.addLine(to: CGPoint(x: CGFloat(i) * stepX, y: size.height - h))
                    }
                    path.addLine(to: CGPoint(x: size.width, y: size.height))
                    path.closeSubpath()
                    return path
                }

                context.fill(channelPath(histogram.shared.red), with: .color(Color.red.opacity(0.42)))
                context.fill(channelPath(histogram.shared.green), with: .color(Color.green.opacity(0.42)))
                context.fill(channelPath(histogram.shared.blue), with: .color(Color.blue.opacity(0.45)))

                var lumaStroke = Path()
                if histogram.luminance.count == bins {
                    for i in 0..<bins {
                        let pt = CGPoint(
                            x: CGFloat(i) * stepX,
                            y: size.height - CGFloat(min(max(histogram.luminance[i], 0), 1)) * (size.height - 3)
                        )
                        if i == 0 { lumaStroke.move(to: pt) } else { lumaStroke.addLine(to: pt) }
                    }
                }
                context.stroke(lumaStroke, with: .color(Color.white.opacity(0.85)), lineWidth: 1.0)
            }
            .frame(width: 82, height: 32)
            .background(Color.black.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(clippedRatio > 0.005 ? CameraTheme.alertRed : CameraTheme.subtleStroke, lineWidth: 1)
            )

            if clippedRatio > 0.005 {
                Circle()
                    .fill(CameraTheme.alertRed)
                    .frame(width: 6, height: 6)
                    .padding(3)
            }
        }
    }
}
