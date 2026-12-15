import CoreGraphics
import ImageIO
import SwiftUI
import UIKit

/// 相机主界面：顶部技术监看栏 + 3:4 专业取景器 + 手动操控台 + 底部机械快门栏
internal struct CameraRootView: View {
    @Bindable internal var camera: CameraController
    @Bindable internal var store: NegativeStore

    @State private var showReviewSheet: Bool = false
    @State private var showStorageSheet: Bool = false
    @State private var latestThumbnail: CGImage?
    @State private var bulbPulseActive: Bool = false

    internal init(camera: CameraController, store: NegativeStore) {
        self.camera = camera
        self.store = store
    }

    internal var body: some View {
        VStack(spacing: 6) {
            TopMonitorHUD(
                camera: camera,
                onOpenStorageSettings: {
                    CameraTheme.lightTick()
                    showStorageSheet = true
                }
            )

            ViewfinderCanvasView(camera: camera)
                .padding(.horizontal, 8)
                .frame(maxHeight: .infinity)

            ControlDeckView(camera: camera)

            mechanicalShutterBar
        }
        .background(CameraTheme.bodyBackground.ignoresSafeArea())
        .task(id: store.recentNegatives.first?.fileURL) {
            await refreshLatestThumbnail()
        }
        .onChange(of: isLiveBulbRunning) { _, active in
            if active {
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
        .padding(.top, 4)
        .padding(.bottom, 10)
        .background(CameraTheme.bodyBackground)
    }

    // MARK: - Left: Recent Negative Thumbnail & Format Badge

    private var recentNegativeButton: some View {
        let latest = store.recentNegatives.first
        let count = store.recentNegatives.count

        return Button {
            CameraTheme.lightTick()
            showReviewSheet = true
        } label: {
            HStack(spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(CameraTheme.cardBackground)

                        if let latestThumbnail {
                            Image(decorative: latestThumbnail, scale: 1.0)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 54, height: 54)
                                .clipped()
                        } else {
                            Image(systemName: "film")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(CameraTheme.secondaryText)
                        }
                    }
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(
                                latest != nil ? CameraTheme.amberAccent.opacity(0.55) : CameraTheme.subtleStroke,
                                lineWidth: 1.1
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
                            .offset(x: 4, y: -4)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(latest?.formatBadge ?? "极速验片")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(latest != nil ? CameraTheme.amberAccent : CameraTheme.secondaryText)
                        .lineLimit(1)

                    Text(count > 0 ? "100% 合焦验片" : "暂无底片")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(CameraTheme.secondaryText)
                        .lineLimit(1)
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Center: Dual-Ring Precision Mechanical Shutter

    private var precisionShutterButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            camera.triggerShutterOrStopBulb()
        } label: {
            ZStack {
                if isLiveBulbRunning {
                    Circle()
                        .stroke(CameraTheme.alertRed.opacity(bulbPulseActive ? 0.55 : 0.15), lineWidth: 6)
                        .frame(width: 82, height: 82)
                        .scaleEffect(bulbPulseActive ? 1.07 : 0.96)
                }

                // 外圈阳极氧化金属机械环
                Circle()
                    .fill(CameraTheme.deckBackground)
                    .frame(width: 74, height: 74)
                    .overlay(
                        Circle()
                            .stroke(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.65),
                                        Color.white.opacity(0.18),
                                        Color.white.opacity(0.45)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 3.2
                            )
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
                    .frame(width: 58, height: 58)

                Circle()
                    .stroke(CameraTheme.bodyBackground.opacity(0.55), lineWidth: 1.4)
                    .frame(width: 50, height: 50)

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
            ZStack {
                Circle()
                    .fill(CameraTheme.alertRed)
                    .frame(width: 58, height: 58)

                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 20, height: 20)
            }

        case .capturing(let current, let total, _):
            let progress = Double(current) / Double(max(total, 1))
            ZStack {
                Circle()
                    .fill(CameraTheme.cardBackground)
                    .frame(width: 58, height: 58)

                Circle()
                    .trim(from: 0, to: CGFloat(min(max(progress, 0.08), 1.0)))
                    .stroke(
                        CameraTheme.amberAccent,
                        style: StrokeStyle(lineWidth: 4.0, lineCap: .round)
                    )
                    .frame(width: 54, height: 54)
                    .rotationEffect(.degrees(-90))

                Text("\(current)/\(total)")
                    .font(.system(size: 11, weight: .heavy, design: .monospaced))
                    .foregroundStyle(CameraTheme.amberAccent)
            }

        case .waitingForGyroStability, .merging:
            ZStack {
                Circle()
                    .fill(CameraTheme.cardBackground)
                    .frame(width: 58, height: 58)

                Circle()
                    .stroke(CameraTheme.amberAccent.opacity(0.75), lineWidth: 2.4)
                    .frame(width: 54, height: 54)

                ProgressView()
                    .tint(CameraTheme.amberAccent)
            }

        case .countdown(let secondsRemaining):
            ZStack {
                Circle()
                    .fill(CameraTheme.cardBackground)
                    .frame(width: 58, height: 58)

                Circle()
                    .stroke(CameraTheme.amberAccent, lineWidth: 2.5)
                    .frame(width: 54, height: 54)

                Text("\(secondsRemaining)s")
                    .font(.system(size: 15, weight: .heavy, design: .monospaced))
                    .foregroundStyle(CameraTheme.amberAccent)
            }
        }
    }

    // MARK: - Right: Compact Tactical Controls (AE/AF Lock & RS Directory)

    private var tacticalRightButtons: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Button {
                camera.isAEAFLocked.toggle()
                CameraTheme.lightTick()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: camera.isAEAFLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 10, weight: .bold))
                    Text("AE/AF 锁")
                        .font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(camera.isAEAFLocked ? .black : .white)
                .frame(width: 96, height: 31)
                .background(camera.isAEAFLocked ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(
                            camera.isAEAFLocked ? CameraTheme.amberAccent : CameraTheme.subtleStroke,
                            lineWidth: 0.9
                        )
                )
            }
            .buttonStyle(.plain)

            Button {
                CameraTheme.lightTick()
                showStorageSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: store.isUsingSharedFolder ? "link.circle.fill" : "folder.badge.gearshape")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(store.isUsingSharedFolder ? CameraTheme.levelGreen : CameraTheme.amberAccent)
                    Text("RS 目录")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                }
                .frame(width: 96, height: 31)
                .background(CameraTheme.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(
                            store.isUsingSharedFolder ? CameraTheme.levelGreen.opacity(0.6) : CameraTheme.subtleStroke,
                            lineWidth: 0.9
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
