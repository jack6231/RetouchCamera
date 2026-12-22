import SwiftUI

/// 顶部极简单行技术监看栏：底片格式菜单 + 监看浮窗开关 + 右侧迷你 RGB 直方图
internal struct TopMonitorHUD: View {
    @Bindable internal var camera: CameraController
    @Binding internal var isMonitorPopoverOpen: Bool

    @State private var isHistogramVisible: Bool = true

    internal init(camera: CameraController, isMonitorPopoverOpen: Binding<Bool>) {
        self.camera = camera
        self._isMonitorPopoverOpen = isMonitorPopoverOpen
    }

    internal var body: some View {
        HStack(spacing: 8) {
            formatMenuPill
            monitorPopoverButton
            stabilityStatusBadge

            Spacer(minLength: 4)

            histogramControl
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: - Left: Format Menu Pill

    private var formatMenuPill: some View {
        Menu {
            ForEach(NegativeFormat.allCases) { fmt in
                Button {
                    camera.negativeFormat = fmt
                    CameraTheme.lightTick()
                } label: {
                    Label(
                        "\(fmt.badge) — \(fmt.subtitle)",
                        systemImage: camera.negativeFormat == fmt ? "checkmark.circle.fill" : "circle"
                    )
                }
                .disabled(fmt == .appleProRAW && !camera.supportsAppleProRAW)
            }
        } label: {
            HStack(spacing: 4) {
                Text(effectiveFormatBadge)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(0.75)
            }
            .foregroundStyle(CameraTheme.amberAccent)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(CameraTheme.surfaceFill)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(CameraTheme.subtleStroke, lineWidth: 0.8)
            )
        }
    }

    // MARK: - Left: Monitor Glass Popover Toggle

    private var monitorPopoverButton: some View {
        Button {
            withAnimation(.snappy(duration: 0.22)) {
                isMonitorPopoverOpen.toggle()
            }
            CameraTheme.lightTick()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "eye")
                    .font(.system(size: 11, weight: .semibold))
                    .rotationEffect(.degrees(camera.motion.iconRotationDegrees))
                    .animation(.easeOut(duration: 0.2), value: camera.motion.iconRotationDegrees)

                Text("监看")
                    .font(.system(size: 11, weight: .semibold))

                if camera.shutterTrigger == .gyroStable {
                    Circle()
                        .fill(camera.motion.isGyroStable ? CameraTheme.levelGreen : CameraTheme.alertRed)
                        .frame(width: 6, height: 6)
                } else if camera.shutterTrigger == .timer3s || camera.shutterTrigger == .timer10s {
                    Text(camera.shutterTrigger.shortBadge)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(CameraTheme.amberAccent)
                }
            }
            .foregroundStyle(isMonitorHighlighted ? CameraTheme.amberAccent : Color.white.opacity(0.88))
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(isMonitorHighlighted ? CameraTheme.amberSurface : CameraTheme.surfaceFill)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(
                        isMonitorHighlighted ? CameraTheme.amberAccent : CameraTheme.subtleStroke,
                        lineWidth: isMonitorHighlighted ? 1.0 : 0.8
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Center-Left: Tripod / Safe Shutter Status Pill

    @ViewBuilder
    private var stabilityStatusBadge: some View {
        if camera.motion.isTripodMounted {
            HStack(spacing: 4) {
                Circle()
                    .fill(CameraTheme.levelGreen)
                    .frame(width: 5.5, height: 5.5)
                Text("三脚架")
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(CameraTheme.levelGreen)
            .padding(.horizontal, 7)
            .padding(.vertical, 5.5)
            .background(CameraTheme.levelGreen.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(CameraTheme.levelGreen.opacity(0.42), lineWidth: 0.8)
            )
            .fixedSize(horizontal: true, vertical: false)
        } else if isHandheldProtectedMode {
            HStack(spacing: 3.5) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                Text("安全快门")
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(CameraTheme.amberAccent.opacity(0.85))
            .padding(.horizontal, 7)
            .padding(.vertical, 5.5)
            .background(CameraTheme.amberSurface.opacity(0.70))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(CameraTheme.amberAccent.opacity(0.32), lineWidth: 0.8)
            )
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: - Right: Live RGB Histogram Toggle

    private var histogramControl: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) {
                isHistogramVisible.toggle()
            }
            CameraTheme.lightTick()
        } label: {
            if isHistogramVisible {
                LiveHistogramMiniView(
                    histogram: camera.liveHistogram,
                    clippedRatio: camera.highlightClippedRatio
                )
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 10.5, weight: .semibold))
                        .rotationEffect(.degrees(camera.motion.iconRotationDegrees))
                        .animation(.easeOut(duration: 0.2), value: camera.motion.iconRotationDegrees)

                    Text("直方图")
                        .font(.system(size: 10, weight: .semibold))

                    if camera.highlightClippedRatio > 0.005 {
                        Circle()
                            .fill(CameraTheme.alertRed)
                            .frame(width: 5.5, height: 5.5)
                    }
                }
                .foregroundStyle(camera.highlightClippedRatio > 0.005 ? CameraTheme.alertRed : CameraTheme.secondaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(CameraTheme.surfaceFill)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(
                            camera.highlightClippedRatio > 0.005 ? CameraTheme.alertRed.opacity(0.65) : CameraTheme.subtleStroke,
                            lineWidth: 0.8
                        )
                )
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isHistogramVisible ? "隐藏直方图" : "显示直方图")
    }

    // MARK: - Computed Helpers

    private var isMonitorHighlighted: Bool {
        isMonitorPopoverOpen || camera.focusPeakingEnabled || camera.frameline != .none
    }

    private var isHandheldProtectedMode: Bool {
        camera.captureMode == .exposureBracket
            || camera.captureMode == .longExposure
            || camera.captureMode == .pixelShift
    }

    private var effectiveFormatBadge: String {
        if camera.captureMode != .single || camera.aperture.electronicND != .off {
            return "16-BIT TIFF"
        }
        return camera.negativeFormat.badge
    }
}
