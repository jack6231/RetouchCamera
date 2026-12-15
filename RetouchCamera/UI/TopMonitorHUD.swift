import SwiftUI

/// 顶部技术状态与监看开关栏
internal struct TopMonitorHUD: View {
    @Bindable internal var camera: CameraController
    internal let onOpenStorageSettings: () -> Void

    internal init(camera: CameraController, onOpenStorageSettings: @escaping () -> Void) {
        self.camera = camera
        self.onOpenStorageSettings = onOpenStorageSettings
    }

    internal var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                // 底片格式切换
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
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(CameraTheme.amberAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(CameraTheme.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(CameraTheme.amberAccent.opacity(0.45), lineWidth: 0.8))
                }

                // 防震快门触发模式（含陀螺仪实时稳态指示灯）
                Button {
                    cycleShutterTrigger()
                } label: {
                    HStack(spacing: 4) {
                        if camera.shutterTrigger == .gyroStable {
                            Circle()
                                .fill(camera.motion.isGyroStable ? CameraTheme.levelGreen : CameraTheme.alertRed)
                                .frame(width: 6, height: 6)
                        } else {
                            Image(systemName: camera.shutterTrigger.iconName)
                                .font(.system(size: 10, weight: .semibold))
                        }
                        Text(camera.shutterTrigger.shortBadge)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(CameraTheme.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                // 监看辅助快捷开关：RAW斑马纹 / 峰值对焦 / 水平仪
                monitorTogglePill(title: "ZEBRA", isOn: $camera.zebraEnabled)
                monitorTogglePill(title: "PEAK", isOn: $camera.focusPeakingEnabled)

                Spacer(minLength: 2)

                // 实时 RGB 三通道直方图
                LiveHistogramMiniView(
                    histogram: camera.liveHistogram,
                    clippedRatio: camera.highlightClippedRatio
                )
            }

            // 第二行：实时光学参数遥测条 + RS 图库直连状态
            HStack(spacing: 10) {
                Text(camera.exposureProgram.badge)
                    .font(.system(size: 11, weight: .heavy, design: .monospaced))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(CameraTheme.amberAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 3))

                Text("\(camera.activeLens.displayTitle) \(ExposureScale.formatFStop(camera.activeLens.nominalFNumber))")
                Text(ExposureScale.formatShutter(displayedShutter))
                Text(ExposureScale.formatISO(displayedISO))
                Text("\(displayedKelvin)K")

                if camera.aperture.electronicND != .off {
                    Text(camera.aperture.electronicND.shortBadge)
                        .foregroundStyle(CameraTheme.amberAccent)
                }
                if camera.aperture.captureDepthSidecar {
                    Text("DEPTH")
                        .foregroundStyle(CameraTheme.levelGreen)
                }

                Spacer(minLength: 2)

                Button(action: onOpenStorageSettings) {
                    HStack(spacing: 3) {
                        Image(systemName: camera.store.isUsingSharedFolder ? "link.circle.fill" : "folder.fill")
                            .font(.system(size: 10))
                        Text(camera.store.isUsingSharedFolder ? "RS直连" : "底片库")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(camera.store.isUsingSharedFolder ? CameraTheme.levelGreen : CameraTheme.secondaryText)
                }
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(Color.white.opacity(0.88))
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    private var effectiveFormatBadge: String {
        if camera.captureMode != .single || camera.aperture.electronicND != .off {
            return "16-BIT TIFF"
        }
        return camera.negativeFormat.badge
    }

    private var displayedShutter: Double {
        camera.exposureProgram.controlsShutter ? camera.manualShutterSeconds : camera.liveShutterSeconds
    }

    private var displayedISO: Float {
        camera.exposureProgram.controlsISO ? camera.manualISO : camera.liveISO
    }

    private var displayedKelvin: Int {
        camera.whiteBalance.isManual ? Int(camera.whiteBalance.kelvin) : camera.liveKelvin
    }

    private func monitorTogglePill(title: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
            CameraTheme.lightTick()
        } label: {
            Text(title)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(isOn.wrappedValue ? .black : CameraTheme.secondaryText)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background(isOn.wrappedValue ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
    }

    private func cycleShutterTrigger() {
        let all = ShutterTriggerMode.allCases
        if let idx = all.firstIndex(of: camera.shutterTrigger) {
            camera.shutterTrigger = all[(idx + 1) % all.count]
            CameraTheme.lightTick()
        }
    }
}
