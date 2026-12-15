import SwiftUI

/// 专业取景器视窗：承载实时画面、RAW斑马纹/峰值对焦、旁轴取景框线、双轴水平仪、分离式 AF/AE 对焦测光点与 2.5× 调焦放大镜
internal struct ViewfinderCanvasView: View {
    @Bindable internal var camera: CameraController
    @State private var manualLoupePinned: Bool = false

    internal init(camera: CameraController) {
        self.camera = camera
    }

    internal var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                if let cgImage = camera.viewfinderImage {
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }

                // 三分构图细网格线
                if camera.gridOverlayEnabled {
                    gridLinesOverlay(in: geo.size)
                }

                // 旁轴式无损参考框线（28/35/50/85mm / XPAN 65:24）
                if let normRect = camera.frameline.normalizedRect(for: camera.activeLens) {
                    framelineOverlay(normRect: normRect, in: geo.size)
                }

                // 双轴陀螺仪水平仪 / 俯拍十字准星
                if camera.horizonLevelEnabled {
                    horizonOverlay(in: geo.size)
                }

                // AF 对焦框 + Eye-AF 眼部追焦框 + AE 独立测光点
                focusAndMeteringOverlay(in: geo.size)

                // 2.5× 局部对焦放大镜（滑动手动对焦时自动浮现，或点击右上放大镜常驻）
                if (camera.isAdjustingFocusSlider || manualLoupePinned), let cgImage = camera.viewfinderImage {
                    focusLoupeWindow(image: cgImage, in: geo.size)
                }

                // 右上角视窗快捷浮标（放大镜常驻 / 网格 / 水平仪）
                VStack {
                    HStack {
                        if camera.isUsingSimulatedSensor {
                            Text("OPTICAL SIM")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.55))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Capsule())
                        }
                        Spacer()
                        Button {
                            manualLoupePinned.toggle()
                            CameraTheme.lightTick()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "plus.magnifyingglass")
                                Text("2.5×")
                            }
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(manualLoupePinned ? .black : .white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(manualLoupePinned ? CameraTheme.amberAccent : Color.black.opacity(0.55))
                            .clipShape(Capsule())
                        }
                    }
                    .padding(10)
                    Spacer()
                }

                // 多帧拍摄进度 / 陀螺仪等待 / Live Bulb 实时状态浮层
                if camera.activityState.isBusy {
                    captureActivityBanner
                }

                // 顶部轻提示
                if let toast = camera.toastMessage {
                    VStack {
                        Text(toast)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.78))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(CameraTheme.amberAccent.opacity(0.5), lineWidth: 0.8))
                            .padding(.top, 42)
                        Spacer()
                    }
                    .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture()
                    .onEnded { event in
                        let norm = CGPoint(
                            x: event.location.x / max(geo.size.width, 1),
                            y: event.location.y / max(geo.size.height, 1)
                        )
                        camera.setFocusPoint(norm)
                        camera.setExposurePoint(norm)
                        CameraTheme.lightTick()
                    }
            )
        }
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(CameraTheme.subtleStroke, lineWidth: 1)
        )
    }

    // MARK: - Sub-overlays

    private func gridLinesOverlay(in size: CGSize) -> some View {
        Canvas { ctx, sz in
            var path = Path()
            for idx in 1...2 {
                let x = sz.width * CGFloat(idx) / 3.0
                let y = sz.height * CGFloat(idx) / 3.0
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: sz.height))
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: sz.width, y: y))
            }
            ctx.stroke(path, with: .color(Color.white.opacity(0.18)), lineWidth: 0.6)
        }
        .allowsHitTesting(false)
    }

    private func framelineOverlay(normRect: CGRect, in size: CGSize) -> some View {
        let rect = CGRect(
            x: normRect.minX * size.width,
            y: normRect.minY * size.height,
            width: normRect.width * size.width,
            height: normRect.height * size.height
        )
        return ZStack(alignment: .topLeading) {
            // 框外半透遮罩（提醒构图边界但仍能观察框外动态，仿旁轴亮线取景器）
            Path { p in
                p.addRect(CGRect(origin: .zero, size: size))
                p.addRect(rect)
            }
            .fill(Color.black.opacity(0.28), style: FillStyle(eoFill: true))

            Rectangle()
                .stroke(Color.white.opacity(0.85), lineWidth: 1.2)
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)

            Text(camera.frameline.title)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.65))
                .offset(x: rect.minX + 6, y: rect.minY + 6)
        }
        .allowsHitTesting(false)
    }

    private func horizonOverlay(in size: CGSize) -> some View {
        let locked = camera.motion.isLevelLocked
        let lineColor = locked ? CameraTheme.levelGreen : Color.white.opacity(0.65)
        return ZStack {
            if camera.motion.isFlatLayOverhead {
                // 俯拍桌面十字准星
                Circle()
                    .stroke(lineColor, lineWidth: 1.2)
                    .frame(width: 34, height: 34)
                Circle()
                    .fill(lineColor)
                    .frame(width: 6, height: 6)
                    .offset(
                        x: CGFloat(camera.motion.rollDegrees) * 1.2,
                        y: CGFloat(camera.motion.pitchDegrees > 0 ? (90 - camera.motion.pitchDegrees) : (-90 - camera.motion.pitchDegrees)) * 1.2
                    )
            } else {
                // 常规水平滚转标尺
                HStack(spacing: 48) {
                    Rectangle().fill(Color.white.opacity(0.45)).frame(width: 16, height: 1.2)
                    Rectangle().fill(Color.white.opacity(0.45)).frame(width: 16, height: 1.2)
                }
                Rectangle()
                    .fill(lineColor)
                    .frame(width: 68, height: locked ? 2.0 : 1.2)
                    .rotationEffect(.degrees(-camera.motion.rollDegrees))
            }
        }
        .position(x: size.width * 0.5, y: size.height * 0.5)
        .allowsHitTesting(false)
    }

    private func focusAndMeteringOverlay(in size: CGSize) -> some View {
        let afPos = CGPoint(
            x: camera.focusPointNormalized.x * size.width,
            y: camera.focusPointNormalized.y * size.height
        )
        let aePos = CGPoint(
            x: camera.exposurePointNormalized.x * size.width,
            y: camera.exposurePointNormalized.y * size.height
        )
        let separated = hypot(afPos.x - aePos.x, afPos.y - aePos.y) > 22

        return ZStack {
            // AF 对焦方框
            RoundedRectangle(cornerRadius: 3)
                .stroke(camera.isAEAFLocked ? CameraTheme.amberAccent : Color.white.opacity(0.9), lineWidth: 1.4)
                .frame(width: 56, height: 56)
                .position(afPos)
                .allowsHitTesting(false)

            // Eye-AF 眼部自动锁定绿框
            if let eye = camera.detectedEyePointNormalized, camera.eyeAFEnabled, !camera.isManualFocus {
                RoundedRectangle(cornerRadius: 2)
                    .stroke(CameraTheme.levelGreen, lineWidth: 1.5)
                    .frame(width: 26, height: 26)
                    .position(x: eye.x * size.width, y: eye.y * size.height)
                    .allowsHitTesting(false)
            }

            // AE 独立测光圆点（可单独拖去高光或阴影区分离测光）
            HStack(spacing: 2) {
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 13, weight: .bold))
                if separated {
                    Text("AE")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                }
            }
            .foregroundStyle(CameraTheme.amberAccent)
            .padding(6)
            .background(Color.black.opacity(separated ? 0.55 : 0.01))
            .clipShape(Capsule())
            .position(separated ? aePos : CGPoint(x: min(afPos.x + 44, size.width - 24), y: afPos.y))
            .gesture(
                DragGesture()
                    .onChanged { drag in
                        let norm = CGPoint(
                            x: drag.location.x / max(size.width, 1),
                            y: drag.location.y / max(size.height, 1)
                        )
                        camera.setExposurePoint(norm)
                    }
            )
        }
    }

    private func focusLoupeWindow(image: CGImage, in size: CGSize) -> some View {
        let cropFraction: CGFloat = 0.22
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        let cx = camera.focusPointNormalized.x * imgW
        let cy = camera.focusPointNormalized.y * imgH
        let cw = max(imgW * cropFraction, 48)
        let ch = max(imgH * cropFraction, 48)
        let cropRect = CGRect(
            x: min(max(cx - cw * 0.5, 0), max(imgW - cw, 0)),
            y: min(max(cy - ch * 0.5, 0), max(imgH - ch, 0)),
            width: min(cw, imgW),
            height: min(ch, imgH)
        )
        let cropped = image.cropping(to: cropRect) ?? image

        return VStack(spacing: 4) {
            Image(decorative: cropped, scale: 1.0)
                .resizable()
                .interpolation(.none)
                .scaledToFill()
                .frame(width: 124, height: 124)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(CameraTheme.amberAccent, lineWidth: 1.6)
                )
                .shadow(color: .black.opacity(0.65), radius: 10)

            Text(String(format: "MF %.2f · 2.5×", camera.isManualFocus ? camera.manualLensPosition : camera.liveLensPosition))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(CameraTheme.amberAccent)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.75))
                .clipShape(Capsule())
        }
        .position(x: size.width - 78, y: 92)
        .allowsHitTesting(false)
    }

    private var captureActivityBanner: some View {
        VStack(spacing: 6) {
            switch camera.activityState {
            case .idle:
                EmptyView()
            case .waitingForGyroStability:
                HStack(spacing: 6) {
                    ProgressView().tint(CameraTheme.amberAccent).scaleEffect(0.8)
                    Text(String(format: "等待机身静止… (%.1f°/s)", camera.motion.angularSpeedDPS))
                }
            case .countdown(let sec):
                Text("\(sec)")
                    .font(.system(size: 42, weight: .heavy, design: .monospaced))
                    .foregroundStyle(CameraTheme.amberAccent)
            case .capturing(let cur, let total, let label):
                VStack(spacing: 4) {
                    Text("\(label) · 第 \(cur)/\(total) 帧")
                    ProgressView(value: Double(cur), total: Double(max(total, 1)))
                        .tint(CameraTheme.amberAccent)
                        .frame(width: 150)
                }
            case .liveBulb(let elapsed, let count):
                HStack(spacing: 8) {
                    Circle().fill(CameraTheme.alertRed).frame(width: 8, height: 8)
                    Text(String(format: "LIVE BULB %.1fs · %d帧 (点快门停止)", elapsed, count))
                }
            case .merging(let label):
                HStack(spacing: 6) {
                    ProgressView().tint(CameraTheme.amberAccent).scaleEffect(0.8)
                    Text(label)
                }
            }
        }
        .font(.system(size: 12, weight: .bold, design: .monospaced))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.black.opacity(0.82))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(CameraTheme.amberAccent.opacity(0.6), lineWidth: 1))
    }
}
