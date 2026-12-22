import SwiftUI

/// 最大化专业取景器视窗：实时监看画面 + Halide 竖滑 EV 补偿 + 磨砂浮窗（监看/模式参数）+ 底部浮层焦段/模式胶囊
internal struct ViewfinderCanvasView: View {
    @Bindable internal var camera: CameraController
    @Binding internal var isMonitorPopoverOpen: Bool
    @Binding internal var isModePopoverOpen: Bool
    internal let onDismissAllDrawers: () -> Void

    @State private var manualLoupePinned: Bool = false
    @State private var isDraggingEV: Bool = false
    @State private var showEVGauge: Bool = false
    @State private var evDragStartValue: Float = 0.0
    @State private var lastHapticEV: Float = 0.0
    @State private var evGaugeHideTask: Task<Void, Never>?

    internal init(
        camera: CameraController,
        isMonitorPopoverOpen: Binding<Bool>,
        isModePopoverOpen: Binding<Bool>,
        onDismissAllDrawers: @escaping () -> Void
    ) {
        self.camera = camera
        self._isMonitorPopoverOpen = isMonitorPopoverOpen
        self._isModePopoverOpen = isModePopoverOpen
        self.onDismissAllDrawers = onDismissAllDrawers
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

                // 取景器主手势层（位于浮窗与可拖动 AE 太阳下方：点选对焦并收起抽屉 + Halide 竖滑调 EV）
                Color.clear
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
                                onDismissAllDrawers()
                                CameraTheme.lightTick()
                            }
                    )
                    .simultaneousGesture(verticalEVDragGesture)

                // AF 对焦框 + Eye-AF 眼部追焦框 + AE 独立测光点
                focusAndMeteringOverlay(in: geo.size)

                // 2.5× 局部对焦放大镜（滑动手动对焦时自动浮现，或由监看浮窗常驻开启）
                if (camera.isAdjustingFocusSlider || manualLoupePinned), let cgImage = camera.viewfinderImage {
                    focusLoupeWindow(image: cgImage, in: geo.size)
                }

                // 右边缘 Halide 竖向 EV 刻度标尺（竖滑时浮现，松手约 0.9s 后自动隐去）
                if showEVGauge {
                    evScrubberGauge
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .padding(.trailing, 12)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }

                // 顶部左角仿真源角标（仅模拟器模式显示）
                if camera.isUsingSimulatedSensor && !isMonitorPopoverOpen {
                    VStack {
                        HStack {
                            Text("OPTICAL SIM")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.6))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Capsule())
                            Spacer()
                        }
                        .padding(10)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }

                // 多帧拍摄进度 / 陀螺仪等待 / Live Bulb 实时状态浮层
                if camera.activityState.isBusy {
                    captureActivityBanner
                }

                // 顶部轻提示
                if let toast = camera.toastMessage {
                    VStack {
                        Text(toast)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.78))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(CameraTheme.amberAccent.opacity(0.5), lineWidth: 0.8))
                            .padding(.top, isMonitorPopoverOpen ? 10 : 14)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }

                // 顶部磨砂监看设置浮窗
                if isMonitorPopoverOpen {
                    VStack {
                        monitorGlassPopover
                            .padding(.horizontal, 10)
                            .padding(.top, 10)
                        Spacer()
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // 底部磨砂浮层区：模式参数浮窗 + 焦段/模式胶囊栏
                if !camera.activityState.isBusy {
                    VStack(spacing: 8) {
                        Spacer()

                        if isModePopoverOpen {
                            modeConfigGlassPopover
                                .padding(.horizontal, 10)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }

                        bottomOverlayStrip
                            .padding(.horizontal, 10)
                            .padding(.bottom, 10)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(CameraTheme.subtleStroke, lineWidth: 0.8)
        )
    }

    // MARK: - Halide Vertical Drag-to-EV Gesture & Right-Edge Gauge

    private var verticalEVDragGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                guard !isMonitorPopoverOpen && !isModePopoverOpen else { return }
                let dx = abs(value.translation.width)
                let dy = abs(value.translation.height)
                if !isDraggingEV {
                    guard dy > dx * 1.2 else { return }
                    isDraggingEV = true
                    evDragStartValue = camera.exposureBiasEV
                    lastHapticEV = camera.exposureBiasEV
                    evGaugeHideTask?.cancel()
                    withAnimation(.easeOut(duration: 0.14)) {
                        showEVGauge = true
                    }
                }
                let deltaEV = Float(-value.translation.height / 58.0)
                let clamped = min(max(evDragStartValue + deltaEV, -3.0), 3.0)
                let quantized = (clamped * 10.0).rounded() / 10.0
                if abs(quantized - camera.exposureBiasEV) >= 0.05 {
                    if camera.exposureProgram == .manual {
                        camera.exposureProgram = .isoPriority
                    }
                    camera.exposureBiasEV = quantized
                    if abs(quantized - lastHapticEV) >= 0.25 || (quantized == 0.0 && lastHapticEV != 0.0) {
                        CameraTheme.detentTick()
                        lastHapticEV = quantized
                    }
                }
            }
            .onEnded { _ in
                guard isDraggingEV else { return }
                isDraggingEV = false
                scheduleEVGaugeAutoHide()
            }
    }

    private func scheduleEVGaugeAutoHide() {
        evGaugeHideTask?.cancel()
        evGaugeHideTask = Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.24)) {
                showEVGauge = false
            }
        }
    }

    private var evScrubberGauge: some View {
        let trackHeight: CGFloat = 110
        let normalized = CGFloat(min(max((camera.exposureBiasEV + 3.0) / 6.0, 0.0), 1.0))
        let thumbY = (1.0 - normalized) * trackHeight
        let midY = trackHeight * 0.5
        let fillTop = min(thumbY, midY)
        let fillHeight = abs(thumbY - midY)

        return VStack(spacing: 6) {
            Text(ExposureScale.formatEV(camera.exposureBiasEV))
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(CameraTheme.amberAccent)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.75))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(CameraTheme.amberAccent.opacity(0.45), lineWidth: 0.8))

            ZStack(alignment: .top) {
                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(width: 3, height: trackHeight)

                // 0 EV 中心基准线
                Rectangle()
                    .fill(Color.white.opacity(0.7))
                    .frame(width: 9, height: 1.2)
                    .offset(y: midY - 0.6)

                // 中心到当前 EV 的琥珀色进度条
                Capsule()
                    .fill(CameraTheme.amberAccent)
                    .frame(width: 3, height: max(fillHeight, 2))
                    .offset(y: fillTop)

                // 琥珀色滑块圆点
                Circle()
                    .fill(CameraTheme.amberAccent)
                    .frame(width: 11, height: 11)
                    .shadow(color: .black.opacity(0.6), radius: 3)
                    .offset(y: thumbY - 5.5)
            }
            .frame(width: 18, height: trackHeight)
            .padding(.vertical, 8)
            .padding(.horizontal, 4)
            .background(Color.black.opacity(0.58))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(CameraTheme.subtleStroke, lineWidth: 0.7))
        }
    }

    // MARK: - Top Floating Monitor Glass Popover

    private var monitorGlassPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("监看与触发")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.white)

                Spacer()

                Button {
                    manualLoupePinned.toggle()
                    CameraTheme.lightTick()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.system(size: 10, weight: .bold))
                        Text("2.5× 放大镜常驻")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(manualLoupePinned ? .black : Color.white.opacity(0.88))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(manualLoupePinned ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        isMonitorPopoverOpen = false
                    }
                    CameraTheme.lightTick()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(CameraTheme.secondaryText)
                        .frame(width: 24, height: 24)
                        .background(CameraTheme.surfaceFill)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            // 4-column toggle grid
            HStack(spacing: 6) {
                monitorGridToggle(
                    title: "斑马纹",
                    icon: "sun.max.trianglebadge.exclamationmark",
                    isOn: $camera.zebraEnabled
                )
                monitorGridToggle(
                    title: "峰值对焦",
                    icon: "scope",
                    isOn: $camera.focusPeakingEnabled
                )
                monitorGridToggle(
                    title: "水平仪",
                    icon: "level",
                    isOn: $camera.horizonLevelEnabled
                )
                monitorGridToggle(
                    title: "三分网格",
                    icon: "grid",
                    isOn: $camera.gridOverlayEnabled
                )
            }

            // Frameline chips row
            VStack(alignment: .leading, spacing: 4) {
                Text("旁轴框线")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(CameraTheme.secondaryText)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(FramelineGuide.allCases) { guide in
                            let selected = camera.frameline == guide
                            Button {
                                camera.frameline = guide
                                CameraTheme.lightTick()
                            } label: {
                                Text(shortFramelineTitle(guide))
                                    .font(.system(size: 10.5, weight: selected ? .bold : .medium, design: .monospaced))
                                    .foregroundStyle(selected ? .black : Color.white.opacity(0.88))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Shutter Trigger chips row
            VStack(alignment: .leading, spacing: 4) {
                Text("快门触发")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(CameraTheme.secondaryText)

                HStack(spacing: 5) {
                    ForEach(ShutterTriggerMode.allCases) { trigger in
                        let selected = camera.shutterTrigger == trigger
                        Button {
                            camera.shutterTrigger = trigger
                            CameraTheme.lightTick()
                        } label: {
                            HStack(spacing: 4) {
                                if trigger == .gyroStable {
                                    Circle()
                                        .fill(camera.motion.isGyroStable ? CameraTheme.levelGreen : CameraTheme.alertRed)
                                        .frame(width: 5.5, height: 5.5)
                                }
                                Text(shortTriggerTitle(trigger))
                                    .font(.system(size: 10.5, weight: selected ? .bold : .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(selected ? .black : Color.white.opacity(0.88))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5.5)
                            .padding(.horizontal, 4)
                            .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(11)
        .background(CameraTheme.glassBackground)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(CameraTheme.subtleStroke, lineWidth: 0.9)
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }

    private func monitorGridToggle(title: String, icon: String, isOn: Binding<Bool>) -> some View {
        let active = isOn.wrappedValue
        return Button {
            isOn.wrappedValue.toggle()
            CameraTheme.lightTick()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? CameraTheme.amberAccent : Color.white.opacity(0.75))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(active ? CameraTheme.amberSurface : CameraTheme.surfaceFill)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(active ? CameraTheme.amberAccent : CameraTheme.subtleStroke, lineWidth: active ? 1.0 : 0.6)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Floating Mode Config Glass Popover

    private var modeConfigGlassPopover: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(camera.captureMode.title)
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.white)

                Text(camera.captureMode.shortTag)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(CameraTheme.amberAccent)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(CameraTheme.amberSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                Spacer()

                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        isModePopoverOpen = false
                    }
                    CameraTheme.lightTick()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(CameraTheme.secondaryText)
                        .frame(width: 24, height: 24)
                        .background(CameraTheme.surfaceFill)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            modeConfigBody
        }
        .padding(11)
        .background(CameraTheme.glassBackground)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(CameraTheme.subtleStroke, lineWidth: 0.9)
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }

    @ViewBuilder
    private var modeConfigBody: some View {
        switch camera.captureMode {
        case .single:
            VStack(spacing: 8) {
                HStack(spacing: 5) {
                    ForEach(ExposureProgram.allCases) { prog in
                        let selected = camera.exposureProgram == prog
                        Button {
                            camera.exposureProgram = prog
                            CameraTheme.lightTick()
                        } label: {
                            Text(prog.badge)
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(selected ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 6) {
                    modeToggleChip(
                        title: "ETTR 护高光",
                        isOn: $camera.ettrHighlightProtection,
                        activeColor: CameraTheme.amberAccent
                    )

                    modeToggleChip(
                        title: "采集深度图",
                        isOn: Binding(
                            get: { camera.aperture.captureDepthSidecar },
                            set: { camera.aperture.captureDepthSidecar = $0 }
                        ),
                        activeColor: CameraTheme.levelGreen
                    )
                }
            }

        case .longExposure:
            VStack(spacing: 8) {
                HStack(spacing: 5) {
                    ForEach(LongExposureStackMode.allCases) { mode in
                        let selected = camera.longExposure.stackMode == mode
                        Button {
                            camera.longExposure.stackMode = mode
                            CameraTheme.lightTick()
                        } label: {
                            Text(shortStackModeTitle(mode))
                                .font(.system(size: 10.5, weight: selected ? .bold : .medium))
                                .foregroundStyle(selected ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        Button {
                            camera.longExposure.isLiveBulb.toggle()
                            CameraTheme.lightTick()
                        } label: {
                            Text("LIVE BULB 实时显影")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(camera.longExposure.isLiveBulb ? .white : Color.white.opacity(0.8))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5.5)
                                .background(camera.longExposure.isLiveBulb ? CameraTheme.alertRed : CameraTheme.surfaceFill)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        ForEach(LongExposureSettings.presetDurations, id: \.self) { sec in
                            let selected = !camera.longExposure.isLiveBulb && abs(camera.longExposure.durationSeconds - sec) < 0.1
                            Button {
                                camera.longExposure.isLiveBulb = false
                                camera.longExposure.durationSeconds = sec
                                CameraTheme.lightTick()
                            } label: {
                                Text("\(Int(sec))s")
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(selected ? .black : .white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5.5)
                                    .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

        case .exposureBracket:
            VStack(spacing: 8) {
                HStack(spacing: 5) {
                    ForEach(ExposureBracketSettings.supportedCounts, id: \.self) { count in
                        let selected = camera.exposureBracket.frameCount == count
                        Button {
                            camera.exposureBracket.frameCount = count
                            CameraTheme.lightTick()
                        } label: {
                            Text("\(count) 张")
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(selected ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5.5)
                                .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(ExposureBracketSettings.supportedSteps, id: \.self) { step in
                            let selected = abs(camera.exposureBracket.stepEV - step) < 0.05
                            Button {
                                camera.exposureBracket.stepEV = step
                                CameraTheme.lightTick()
                            } label: {
                                Text(String(format: "±%.1f EV", step))
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(selected ? .black : .white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                HStack(spacing: 6) {
                    deliveryOptionChip(
                        title: "机内 16-bit HDR",
                        selected: camera.exposureBracket.delivery == .merge16BitTIFF
                    ) {
                        camera.exposureBracket.delivery = .merge16BitTIFF
                    }
                    deliveryOptionChip(
                        title: "存原始序列",
                        selected: camera.exposureBracket.delivery == .rawSequenceFolder
                    ) {
                        camera.exposureBracket.delivery = .rawSequenceFolder
                    }
                }
            }

        case .focusBracket:
            FocusBracketDualRailView(camera: camera)

        case .pixelShift:
            VStack(spacing: 8) {
                HStack(spacing: 5) {
                    ForEach(PixelShiftSettings.supportedCounts, id: \.self) { count in
                        let selected = camera.pixelShift.frameCount == count
                        Button {
                            camera.pixelShift.frameCount = count
                            CameraTheme.lightTick()
                        } label: {
                            Text("\(count) 帧")
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(selected ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5.5)
                                .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 6) {
                    ForEach(PixelShiftOutputScale.allCases) { scale in
                        let selected = camera.pixelShift.outputScale == scale
                        Button {
                            camera.pixelShift.outputScale = scale
                            CameraTheme.lightTick()
                        } label: {
                            Text(scale == .superRes2x ? "2× 超分" : "1× 真彩")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(selected ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    modeToggleChip(
                        title: "除鬼影",
                        isOn: Binding(
                            get: { camera.pixelShift.deghostingEnabled },
                            set: { camera.pixelShift.deghostingEnabled = $0 }
                        ),
                        activeColor: CameraTheme.levelGreen
                    )
                }
            }
        }
    }

    private func modeToggleChip(title: String, isOn: Binding<Bool>, activeColor: Color) -> some View {
        let active = isOn.wrappedValue
        return Button {
            isOn.wrappedValue.toggle()
            CameraTheme.lightTick()
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(active ? activeColor : Color.white.opacity(0.28))
                    .frame(width: 5.5, height: 5.5)
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? activeColor : Color.white.opacity(0.8))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 6)
            .background(active ? activeColor.opacity(0.16) : CameraTheme.surfaceFill)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(active ? activeColor.opacity(0.7) : CameraTheme.subtleStroke, lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private func deliveryOptionChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            CameraTheme.lightTick()
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: selected ? .bold : .medium))
                .foregroundStyle(selected ? .black : Color.white.opacity(0.85))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(selected ? CameraTheme.amberAccent : CameraTheme.surfaceFill)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Floating Bottom Overlay Strip (Lens Dock + Mode Config Pill)

    private var bottomOverlayStrip: some View {
        HStack(spacing: 8) {
            // Left: Frosted Capsule Lens Dock
            HStack(spacing: 2) {
                ForEach(camera.availableLenses) { lens in
                    let selected = camera.activeLens == lens
                    Button {
                        camera.activeLens = lens
                        CameraTheme.detentTick()
                    } label: {
                        Text("\(lens.focalLengthMM)")
                            .font(.system(size: 11, weight: selected ? .heavy : .semibold, design: .monospaced))
                            .foregroundStyle(selected ? CameraTheme.amberAccent : Color.white.opacity(0.76))
                            .frame(minWidth: 28, minHeight: 26)
                            .padding(.horizontal, 4)
                            .background(selected ? CameraTheme.surfaceStrong : Color.clear)
                            .clipShape(Capsule())
                            .rotationEffect(.degrees(camera.motion.iconRotationDegrees))
                            .animation(.easeOut(duration: 0.2), value: camera.motion.iconRotationDegrees)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .background(CameraTheme.glassBackground)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())
            .overlay(Capsule().stroke(CameraTheme.subtleStroke, lineWidth: 0.8))

            Spacer(minLength: 4)

            // Right: Frosted Mode Config Pill
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    isModePopoverOpen.toggle()
                }
                CameraTheme.lightTick()
            } label: {
                HStack(spacing: 4) {
                    Text(modeSummaryBadge)
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Image(systemName: isModePopoverOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                }
                .foregroundStyle(isModePopoverOpen ? CameraTheme.amberAccent : .white)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(isModePopoverOpen ? CameraTheme.amberSurface : CameraTheme.glassBackground)
                .background(.ultraThinMaterial)
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(
                        isModePopoverOpen ? CameraTheme.amberAccent : CameraTheme.subtleStroke,
                        lineWidth: isModePopoverOpen ? 1.0 : 0.8
                    )
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var modeSummaryBadge: String {
        switch camera.captureMode {
        case .single:
            return camera.ettrHighlightProtection
                ? "\(camera.exposureProgram.badge) · ETTR"
                : camera.exposureProgram.badge
        case .longExposure:
            return camera.longExposure.isLiveBulb
                ? "LIVE BULB"
                : "\(Int(camera.longExposure.durationSeconds))s · \(shortStackModeTitle(camera.longExposure.stackMode))"
        case .exposureBracket:
            return String(format: "%d张 ±%.1fEV", camera.exposureBracket.frameCount, camera.exposureBracket.stepEV)
        case .focusBracket:
            return "A→B · \(camera.plannedFocusBracketPositions.count)层"
        case .pixelShift:
            return "\(camera.pixelShift.frameCount)帧 · \(camera.pixelShift.outputScale == .superRes2x ? "2×" : "1×")"
        }
    }

    // MARK: - Viewfinder Optical & Monitoring Overlays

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
            RoundedRectangle(cornerRadius: 3)
                .stroke(camera.isAEAFLocked ? CameraTheme.amberAccent : Color.white.opacity(0.9), lineWidth: 1.4)
                .frame(width: 56, height: 56)
                .position(afPos)
                .allowsHitTesting(false)

            if let eye = camera.detectedEyePointNormalized, camera.eyeAFEnabled, !camera.isManualFocus {
                RoundedRectangle(cornerRadius: 2)
                    .stroke(CameraTheme.levelGreen, lineWidth: 1.5)
                    .frame(width: 26, height: 26)
                    .position(x: eye.x * size.width, y: eye.y * size.height)
                    .allowsHitTesting(false)
            }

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
        .allowsHitTesting(false)
    }

    // MARK: - Short Label Helpers

    private func shortFramelineTitle(_ guide: FramelineGuide) -> String {
        switch guide {
        case .none: return "关"
        case .mm28: return "28mm"
        case .mm35: return "35mm"
        case .mm50: return "50mm"
        case .mm85: return "85mm"
        case .xpan65x24: return "XPAN"
        }
    }

    private func shortTriggerTitle(_ trigger: ShutterTriggerMode) -> String {
        switch trigger {
        case .immediate: return "即按即拍"
        case .gyroStable: return "陀螺仪稳态"
        case .timer3s: return "3s"
        case .timer10s: return "10s"
        }
    }

    private func shortStackModeTitle(_ mode: LongExposureStackMode) -> String {
        switch mode {
        case .silkyWaterMean: return "丝滑流水"
        case .lightTrailsMax: return "车轨星轨"
        case .crowdRemovalMedian: return "慢门去路人"
        }
    }
}
