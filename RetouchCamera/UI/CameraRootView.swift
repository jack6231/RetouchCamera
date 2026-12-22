import CoreGraphics
import ImageIO
import SwiftUI
import UIKit

/// 相机主界面（3 段式精密机身）：顶部单行监看栏 + 最大化专业取景器 + 精简操控台与机械快门栏
internal struct CameraRootView: View {
    @Bindable internal var camera: CameraController
    @Bindable internal var store: NegativeStore

    @State private var activeDial: ActiveDialKind? = nil
    @State private var isMonitorPopoverOpen: Bool = false
    @State private var isModePopoverOpen: Bool = false
    @State private var showReviewSheet: Bool = false
    @State private var showStorageSheet: Bool = false
    @State private var latestThumbnail: CGImage?
    @State private var bulbPulseActive: Bool = false

    internal init(camera: CameraController, store: NegativeStore) {
        self.camera = camera
        self.store = store
    }

    internal var body: some View {
        VStack(spacing: 0) {
            TopMonitorHUD(
                camera: camera,
                isMonitorPopoverOpen: $isMonitorPopoverOpen
            )

            ViewfinderCanvasView(
                camera: camera,
                isMonitorPopoverOpen: $isMonitorPopoverOpen,
                isModePopoverOpen: $isModePopoverOpen,
                onDismissAllDrawers: dismissAllDrawers
            )
            .padding(.horizontal, 6)
            .padding(.bottom, 6)

            ControlDeckView(
                camera: camera,
                activeDial: $activeDial,
                onModeChanged: handleModeChanged
            )

            mechanicalShutterBar
        }
        .background(CameraTheme.bodyBackground.ignoresSafeArea())
        .task(id: store.recentNegatives.first?.fileURL) {
            await refreshLatestThumbnail()
        }
        .onChange(of: activeDial) { _, newDial in
            if newDial != nil {
                withAnimation(.snappy(duration: 0.2)) {
                    isMonitorPopoverOpen = false
                    isModePopoverOpen = false
                }
            }
        }
        .onChange(of: isMonitorPopoverOpen) { _, isOpen in
            if isOpen {
                withAnimation(.snappy(duration: 0.2)) {
                    activeDial = nil
                    isModePopoverOpen = false
                }
            }
        }
        .onChange(of: isModePopoverOpen) { _, isOpen in
            if isOpen {
                withAnimation(.snappy(duration: 0.2)) {
                    activeDial = nil
                    isMonitorPopoverOpen = false
                }
            }
        }
        .onChange(of: isLiveBulbRunning) { _, active in
            if active {
                dismissAllDrawers()
                withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                    bulbPulseActive = true
                }
            } else {
                bulbPulseActive = false
            }
        }
        .sheet(isPresented: $showReviewSheet) {
            QuickLoupeReviewSheet(store: store)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showStorageSheet) {
            StorageSettingsSheet(store: store)
                .preferredColorScheme(.dark)
        }
    }

    // MARK: - Drawer & Mode Coordination

    private func dismissAllDrawers() {
        guard activeDial != nil || isMonitorPopoverOpen || isModePopoverOpen else { return }
        withAnimation(.snappy(duration: 0.2)) {
            activeDial = nil
            isMonitorPopoverOpen = false
            isModePopoverOpen = false
        }
    }

    private func handleModeChanged(_ mode: CaptureMode) {
        withAnimation(.snappy(duration: 0.22)) {
            camera.captureMode = mode
            if mode == .focusBracket {
                activeDial = nil
                isMonitorPopoverOpen = false
                isModePopoverOpen = true
                camera.focusPeakingEnabled = true
            } else {
                isModePopoverOpen = false
            }
        }
    }

    // MARK: - Mechanical Shutter Bar

    private var mechanicalShutterBar: some View {
        HStack(spacing: 12) {
            recentNegativeButton
                .frame(maxWidth: .infinity, alignment: .leading)

            precisionShutterButton

            tacticalRightButtons
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(CameraTheme.bodyBackground)
    }

    // MARK: - Left: Recent Negative Thumbnail

    private var recentNegativeButton: some View {
        let latest = store.recentNegatives.first
        let count = store.recentNegatives.count

        return Button {
            CameraTheme.lightTick()
            showReviewSheet = true
        } label: {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(CameraTheme.surfaceFill)

                    if let latestThumbnail {
                        Image(decorative: latestThumbnail, scale: 1.0)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 52, height: 52)
                            .clipped()
                    } else {
                        Image(systemName: "film")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(CameraTheme.secondaryText)
                            .rotationEffect(.degrees(camera.motion.iconRotationDegrees))
                            .animation(.easeOut(duration: 0.2), value: camera.motion.iconRotationDegrees)
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(
                            latest != nil ? CameraTheme.amberAccent.opacity(0.55) : CameraTheme.subtleStroke,
                            lineWidth: 1.0
                        )
                )

                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1.5)
                        .background(CameraTheme.amberAccent)
                        .clipShape(Capsule())
                        .rotationEffect(.degrees(camera.motion.iconRotationDegrees))
                        .animation(.easeOut(duration: 0.2), value: camera.motion.iconRotationDegrees)
                        .offset(x: 4, y: -4)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("极速验片")
    }

    // MARK: - Center: Dual-Ring Precision Mechanical Shutter

    private var precisionShutterButton: some View {
        let gyroReadyGlow = camera.shutterTrigger == .gyroStable
            && camera.motion.isGyroStable
            && !camera.activityState.isBusy

        return Button {
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            camera.triggerShutterOrStopBulb()
        } label: {
            ZStack {
                if isLiveBulbRunning {
                    Circle()
                        .stroke(CameraTheme.alertRed.opacity(bulbPulseActive ? 0.58 : 0.16), lineWidth: 6)
                        .frame(width: 82, height: 82)
                        .scaleEffect(bulbPulseActive ? 1.07 : 0.96)
                } else if gyroReadyGlow {
                    Circle()
                        .stroke(CameraTheme.levelGreen.opacity(0.32), lineWidth: 5)
                        .frame(width: 80, height: 80)
                }

                // 外圈阳极氧化金属机械环（陀螺仪稳态就绪时泛柔和翠绿光环）
                Circle()
                    .fill(CameraTheme.deckBackground)
                    .frame(width: 72, height: 72)
                    .overlay(
                        Circle()
                            .stroke(
                                gyroReadyGlow
                                    ? LinearGradient(
                                        colors: [
                                            CameraTheme.levelGreen,
                                            CameraTheme.levelGreen.opacity(0.65),
                                            CameraTheme.levelGreen
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                    : LinearGradient(
                                        colors: [
                                            Color.white.opacity(0.62),
                                            Color.white.opacity(0.18),
                                            Color.white.opacity(0.45)
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                lineWidth: 3.0
                            )
                    )
                    .shadow(
                        color: gyroReadyGlow ? CameraTheme.levelGreen.opacity(0.45) : .clear,
                        radius: 8
                    )

                shutterInnerCore
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isLiveBulbRunning ? "停止实时B门曝光" : "快门")
    }

    @ViewBuilder
    private var shutterInnerCore: some View {
        switch camera.activityState {
        case .idle:
            ZStack {
                Circle()
                    .fill(Color(white: 0.94))
                    .frame(width: 56, height: 56)

                Circle()
                    .stroke(CameraTheme.bodyBackground.opacity(0.55), lineWidth: 1.4)
                    .frame(width: 48, height: 48)

                if camera.captureMode == .longExposure && camera.longExposure.isLiveBulb {
                    Circle()
                        .fill(CameraTheme.alertRed)
                        .frame(width: 10, height: 10)
                } else if camera.captureMode != .single {
                    Circle()
                        .fill(CameraTheme.amberAccent)
                        .frame(width: 8, height: 8)
                }
            }

        case .liveBulb:
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(CameraTheme.alertRed)
                .frame(width: 24, height: 24)
                .scaleEffect(bulbPulseActive ? 1.06 : 0.94)
                .shadow(color: CameraTheme.alertRed.opacity(0.65), radius: 8)

        case .capturing(let current, let total, _):
            let progress = Double(current) / Double(max(total, 1))
            ZStack {
                Circle()
                    .fill(CameraTheme.surfaceFill)
                    .frame(width: 56, height: 56)

                Circle()
                    .trim(from: 0, to: CGFloat(min(max(progress, 0.08), 1.0)))
                    .stroke(
                        CameraTheme.amberAccent,
                        style: StrokeStyle(lineWidth: 3.8, lineCap: .round)
                    )
                    .frame(width: 52, height: 52)
                    .rotationEffect(.degrees(-90))

                Text("\(current)/\(total)")
                    .font(.system(size: 11, weight: .heavy, design: .monospaced))
                    .foregroundStyle(CameraTheme.amberAccent)
                    .rotationEffect(.degrees(camera.motion.iconRotationDegrees))
                    .animation(.easeOut(duration: 0.2), value: camera.motion.iconRotationDegrees)
            }

        case .waitingForGyroStability, .merging:
            ZStack {
                Circle()
                    .fill(CameraTheme.surfaceFill)
                    .frame(width: 56, height: 56)

                Circle()
                    .stroke(CameraTheme.amberAccent.opacity(0.78), lineWidth: 2.4)
                    .frame(width: 52, height: 52)

                ProgressView()
                    .tint(CameraTheme.amberAccent)
            }

        case .countdown(let secondsRemaining):
            ZStack {
                Circle()
                    .fill(CameraTheme.surfaceFill)
                    .frame(width: 56, height: 56)

                Circle()
                    .stroke(CameraTheme.amberAccent, lineWidth: 2.5)
                    .frame(width: 52, height: 52)

                Text("\(secondsRemaining)s")
                    .font(.system(size: 15, weight: .heavy, design: .monospaced))
                    .foregroundStyle(CameraTheme.amberAccent)
                    .rotationEffect(.degrees(camera.motion.iconRotationDegrees))
                    .animation(.easeOut(duration: 0.2), value: camera.motion.iconRotationDegrees)
            }
        }
    }

    // MARK: - Right: Compact Stacked Tactical Pills (AE/AF Lock & RS Direct)

    private var tacticalRightButtons: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Button {
                camera.isAEAFLocked.toggle()
                CameraTheme.lightTick()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: camera.isAEAFLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 9.5, weight: .bold))
                        .rotationEffect(.degrees(camera.motion.iconRotationDegrees))
                        .animation(.easeOut(duration: 0.2), value: camera.motion.iconRotationDegrees)
                    Text("AE/AF")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                }
                .foregroundStyle(camera.isAEAFLocked ? .black : .white)
                .frame(width: 84, height: 28)
                .background(camera.isAEAFLocked ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(
                            camera.isAEAFLocked ? CameraTheme.amberAccent : CameraTheme.subtleStroke,
                            lineWidth: 0.8
                        )
                )
            }
            .buttonStyle(.plain)

            Button {
                CameraTheme.lightTick()
                showStorageSheet = true
            } label: {
                HStack(spacing: 4) {
                    if store.isUsingSharedFolder {
                        Circle()
                            .fill(CameraTheme.levelGreen)
                            .frame(width: 6, height: 6)
                        Text("RS直连")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(CameraTheme.levelGreen)
                    } else {
                        Image(systemName: "folder")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(CameraTheme.amberAccent)
                        Text("RS 目录")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 84, height: 28)
                .background(
                    store.isUsingSharedFolder
                        ? CameraTheme.levelGreen.opacity(0.14)
                        : CameraTheme.surfaceFill
                )
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(
                            store.isUsingSharedFolder ? CameraTheme.levelGreen.opacity(0.6) : CameraTheme.subtleStroke,
                            lineWidth: 0.8
                        )
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Helpers

    private var isLiveBulbRunning: Bool {
        if case .liveBulb = camera.activityState {
            return true
        }
        return false
    }

    private func refreshLatestThumbnail() async {
        guard let url = store.recentNegatives.first?.fileURL else {
            latestThumbnail = nil
            return
        }
        let decoded = await Task.detached(priority: .userInitiated) {
            Self.decodeThumbnail(at: url, maxPixelSize: 160)
        }.value
        latestThumbnail = decoded
    }

    private nonisolated static func decodeThumbnail(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
