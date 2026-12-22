import SwiftUI

/// 底部精密刻度拨盘当前激活的参数类型
internal enum ActiveDialKind: String, CaseIterable, Identifiable {
    case shutter
    case iso
    case focus
    case whiteBalance
    case apertureND

    internal var id: String { rawValue }
}

/// 底部精简专业操控台：5 格「状态即开关」遥测条 + 按需展开单槽精密刻度滚轮 + 极简 5 模式条
internal struct ControlDeckView: View {
    private static let focusStepCount: Int = 21
    private static let kelvinStops: [Int] = [
        2400, 2600, 2800, 3000, 3200, 3400, 3600, 3800, 4000, 4200,
        4400, 4600, 4800, 5000, 5200, 5400, 5600, 5800, 6000, 6200,
        6500, 6800, 7200, 7600, 8000, 8500, 9000, 9500
    ]

    @Bindable internal var camera: CameraController
    @Binding internal var activeDial: ActiveDialKind?
    internal let onModeChanged: (CaptureMode) -> Void

    internal init(
        camera: CameraController,
        activeDial: Binding<ActiveDialKind?>,
        onModeChanged: @escaping (CaptureMode) -> Void
    ) {
        self.camera = camera
        self._activeDial = activeDial
        self.onModeChanged = onModeChanged
    }

    internal var body: some View {
        VStack(spacing: 8) {
            // Row 1: 5-cell Status = Trigger Telemetry Bar
            telemetryTriggerBar

            // On-Demand Single-Slot PrecisionTickWheel
            if let dial = activeDial {
                activeDialSlot(for: dial)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Row 2: Slim 5-Mode Strip
            captureModeStrip
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(CameraTheme.deckBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(CameraTheme.subtleStroke)
                .frame(height: 0.5)
        }
        .opacity(isLiveBulbRunning ? 0.22 : 1.0)
        .allowsHitTesting(!isLiveBulbRunning)
        .animation(.easeInOut(duration: 0.24), value: isLiveBulbRunning)
    }

    // MARK: - Row 1: 5-Cell Telemetry Bar

    private var telemetryTriggerBar: some View {
        HStack(spacing: 5) {
            telemetryCell(
                kind: .shutter,
                label: "快门",
                value: ExposureScale.formatShutter(displayedShutter),
                isManualOverride: camera.exposureProgram.controlsShutter
            )

            telemetryCell(
                kind: .iso,
                label: "ISO",
                value: "\(Int(displayedISO.rounded()))",
                isManualOverride: camera.exposureProgram.controlsISO
            )

            telemetryCell(
                kind: .focus,
                label: "对焦",
                value: camera.isManualFocus ? String(format: "%.2f", camera.manualLensPosition) : "AF",
                isManualOverride: camera.isManualFocus
            )

            telemetryCell(
                kind: .whiteBalance,
                label: "WB",
                value: "\(displayedKelvin)K",
                isManualOverride: camera.whiteBalance.isManual
            )

            telemetryCell(
                kind: .apertureND,
                label: "光圈·ND",
                value: camera.aperture.electronicND == .off
                    ? ExposureScale.formatFStop(camera.activeLens.nominalFNumber)
                    : camera.aperture.electronicND.shortBadge,
                isManualOverride: camera.aperture.electronicND != .off
            )
        }
    }

    private func telemetryCell(
        kind: ActiveDialKind,
        label: String,
        value: String,
        isManualOverride: Bool
    ) -> some View {
        let isSelected = activeDial == kind
        return Button {
            withAnimation(.snappy(duration: 0.22)) {
                activeDial = isSelected ? nil : kind
            }
            CameraTheme.lightTick()
        } label: {
            VStack(spacing: 2.5) {
                HStack(spacing: 3) {
                    Text(label)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isSelected ? CameraTheme.amberAccent : CameraTheme.secondaryText)
                        .lineLimit(1)

                    if isManualOverride {
                        Circle()
                            .fill(CameraTheme.amberAccent)
                            .frame(width: 4, height: 4)
                    }
                }

                Text(value)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(isSelected || isManualOverride ? CameraTheme.amberAccent : .white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .rotationEffect(.degrees(camera.motion.iconRotationDegrees))
                    .animation(.easeOut(duration: 0.2), value: camera.motion.iconRotationDegrees)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 3)
            .background(isSelected ? CameraTheme.amberSurface : CameraTheme.surfaceFill)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        isSelected ? CameraTheme.amberAccent : CameraTheme.subtleStroke,
                        lineWidth: isSelected ? 1.0 : 0.6
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - On-Demand PrecisionTickWheel Slot

    @ViewBuilder
    private func activeDialSlot(for dial: ActiveDialKind) -> some View {
        switch dial {
        case .shutter:
            PrecisionTickWheel(
                items: ExposureScale.shutterStopsSeconds.map { ExposureScale.formatShutter($0) },
                selectedIndex: nearestShutterIndex(for: displayedShutter),
                autoLabel: "AUTO",
                isAutoActive: !camera.exposureProgram.controlsShutter,
                onToggleAuto: {
                    toggleShutterAuto()
                },
                onSelectIndex: { index in
                    guard ExposureScale.shutterStopsSeconds.indices.contains(index) else { return }
                    ensureManualShutterEnabled()
                    camera.manualShutterSeconds = ExposureScale.shutterStopsSeconds[index]
                }
            )
            .id(ActiveDialKind.shutter)

        case .iso:
            PrecisionTickWheel(
                items: ExposureScale.isoStops.map { "\(Int($0))" },
                selectedIndex: nearestISOIndex(for: displayedISO),
                autoLabel: "AUTO",
                isAutoActive: !camera.exposureProgram.controlsISO,
                onToggleAuto: {
                    toggleISOAuto()
                },
                onSelectIndex: { index in
                    guard ExposureScale.isoStops.indices.contains(index) else { return }
                    ensureManualISOEnabled()
                    camera.manualISO = ExposureScale.isoStops[index]
                }
            )
            .id(ActiveDialKind.iso)

        case .focus:
            PrecisionTickWheel(
                items: focusStepLabels,
                selectedIndex: currentFocusStepIndex,
                autoLabel: "AF",
                isAutoActive: !camera.isManualFocus,
                onToggleAuto: {
                    camera.isManualFocus.toggle()
                    if camera.isManualFocus {
                        camera.focusPeakingEnabled = true
                    }
                },
                onSelectIndex: { index in
                    let clamped = min(max(index, 0), Self.focusStepCount - 1)
                    if !camera.isManualFocus {
                        camera.isManualFocus = true
                    }
                    camera.manualLensPosition = Float(clamped) / Float(Self.focusStepCount - 1)
                },
                onEditingChanged: { editing in
                    camera.isAdjustingFocusSlider = editing
                }
            )
            .id(ActiveDialKind.focus)
            .onDisappear {
                camera.isAdjustingFocusSlider = false
            }

        case .whiteBalance:
            HStack(spacing: 6) {
                PrecisionTickWheel(
                    items: Self.kelvinStops.map { "\($0)K" },
                    selectedIndex: nearestKelvinIndex(for: displayedKelvin),
                    autoLabel: "AWB",
                    isAutoActive: !camera.whiteBalance.isManual,
                    onToggleAuto: {
                        camera.whiteBalance.isManual.toggle()
                    },
                    onSelectIndex: { index in
                        guard Self.kelvinStops.indices.contains(index) else { return }
                        camera.whiteBalance.isManual = true
                        camera.whiteBalance.kelvin = Float(Self.kelvinStops[index])
                    }
                )
                .id(ActiveDialKind.whiteBalance)

                Button {
                    camera.lockGrayCardWhiteBalance()
                    CameraTheme.lightTick()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "eyedropper.halffull")
                            .font(.system(size: 11, weight: .bold))
                        Text("灰卡")
                            .font(.system(size: 9.5, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 50)
                    .background(Color.black.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(CameraTheme.subtleStroke, lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
            }

        case .apertureND:
            let allND = ElectronicND.allCases
            PrecisionTickWheel(
                items: allND.map { nd in
                    nd == .off
                        ? ExposureScale.formatFStop(camera.activeLens.nominalFNumber)
                        : nd.shortBadge
                },
                selectedIndex: allND.firstIndex(of: camera.aperture.electronicND) ?? 0,
                autoLabel: "ND关",
                isAutoActive: camera.aperture.electronicND == .off,
                onToggleAuto: {
                    if camera.aperture.electronicND == .off {
                        camera.aperture.electronicND = .nd4
                    } else {
                        camera.aperture.electronicND = .off
                    }
                },
                onSelectIndex: { index in
                    guard allND.indices.contains(index) else { return }
                    camera.aperture.electronicND = allND[index]
                }
            )
            .id(ActiveDialKind.apertureND)
        }
    }

    // MARK: - Row 2: Slim 5-Mode Strip

    private var captureModeStrip: some View {
        HStack(spacing: 4) {
            ForEach(CaptureMode.allCases) { mode in
                let selected = camera.captureMode == mode
                Button {
                    onModeChanged(mode)
                    CameraTheme.lightTick()
                } label: {
                    VStack(spacing: 3) {
                        Text(shortModeTitle(for: mode))
                            .font(.system(size: 11.5, weight: selected ? .bold : .medium))
                            .foregroundStyle(selected ? CameraTheme.amberAccent : Color.white.opacity(0.62))
                            .lineLimit(1)

                        Circle()
                            .fill(selected ? CameraTheme.amberAccent : Color.clear)
                            .frame(width: 4, height: 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Telemetry & Wheel Helpers

    private var isLiveBulbRunning: Bool {
        if case .liveBulb = camera.activityState {
            return true
        }
        return false
    }

    private var displayedShutter: Double {
        camera.exposureProgram.controlsShutter ? camera.manualShutterSeconds : camera.liveShutterSeconds
    }

    private var displayedISO: Float {
        camera.exposureProgram.controlsISO ? camera.manualISO : camera.liveISO
    }

    private var displayedKelvin: Int {
        camera.whiteBalance.isManual ? Int(camera.whiteBalance.kelvin.rounded()) : camera.liveKelvin
    }

    private var focusStepLabels: [String] {
        (0..<Self.focusStepCount).map { idx in
            if idx == Self.focusStepCount - 1 {
                return "∞"
            }
            let pos = Float(idx) / Float(Self.focusStepCount - 1)
            return String(format: "%.2f", pos)
        }
    }

    private var currentFocusStepIndex: Int {
        let pos = camera.isManualFocus ? camera.manualLensPosition : camera.liveLensPosition
        let scaled = Int((pos * Float(Self.focusStepCount - 1)).rounded())
        return min(max(scaled, 0), Self.focusStepCount - 1)
    }

    private func shortModeTitle(for mode: CaptureMode) -> String {
        switch mode {
        case .single: return "单帧"
        case .longExposure: return "长曝光"
        case .exposureBracket: return "曝光包围"
        case .focusBracket: return "对焦包围"
        case .pixelShift: return "像素位移"
        }
    }

    private func ensureManualShutterEnabled() {
        switch camera.exposureProgram {
        case .auto:
            camera.exposureProgram = .shutterPriority
        case .isoPriority:
            camera.exposureProgram = .manual
        case .shutterPriority, .manual:
            break
        }
    }

    private func toggleShutterAuto() {
        switch camera.exposureProgram {
        case .auto:
            camera.exposureProgram = .shutterPriority
        case .isoPriority:
            camera.exposureProgram = .manual
        case .shutterPriority:
            camera.exposureProgram = .auto
        case .manual:
            camera.exposureProgram = .isoPriority
        }
    }

    private func ensureManualISOEnabled() {
        switch camera.exposureProgram {
        case .auto:
            camera.exposureProgram = .isoPriority
        case .shutterPriority:
            camera.exposureProgram = .manual
        case .isoPriority, .manual:
            break
        }
    }

    private func toggleISOAuto() {
        switch camera.exposureProgram {
        case .auto:
            camera.exposureProgram = .isoPriority
        case .shutterPriority:
            camera.exposureProgram = .manual
        case .isoPriority:
            camera.exposureProgram = .auto
        case .manual:
            camera.exposureProgram = .shutterPriority
        }
    }

    private func nearestShutterIndex(for seconds: Double) -> Int {
        let targetLog = log2(max(seconds, 1.0 / 16000.0))
        var bestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (idx, stop) in ExposureScale.shutterStopsSeconds.enumerated() {
            let dist = abs(log2(stop) - targetLog)
            if dist < bestDist {
                bestDist = dist
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private func nearestISOIndex(for iso: Float) -> Int {
        var bestIdx = 0
        var bestDist = Float.greatestFiniteMagnitude
        for (idx, stop) in ExposureScale.isoStops.enumerated() {
            let dist = abs(stop - iso)
            if dist < bestDist {
                bestDist = dist
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private func nearestKelvinIndex(for kelvin: Int) -> Int {
        var bestIdx = 0
        var bestDist = Int.max
        for (idx, stop) in Self.kelvinStops.enumerated() {
            let dist = abs(stop - kelvin)
            if dist < bestDist {
                bestDist = dist
                bestIdx = idx
            }
        }
        return bestIdx
    }
}
