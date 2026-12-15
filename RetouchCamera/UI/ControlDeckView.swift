import SwiftUI

/// 手动拨盘当前激活的参数页签
internal enum ActiveDialTab: String, CaseIterable, Identifiable {
    case shutter
    case iso
    case apertureND
    case focus
    case whiteBalance
    case evBias

    internal var id: String { rawValue }

    internal var title: String {
        switch self {
        case .shutter: return "快门"
        case .iso: return "ISO"
        case .apertureND: return "光圈·ND"
        case .focus: return "对焦"
        case .whiteBalance: return "白平衡"
        case .evBias: return "EV"
        }
    }
}

/// 底部专业操控台：物理焦段硬切换 + 五大拍摄模式参数区 + 手动曝光/光圈ND/对焦/白平衡刻度拨盘
internal struct ControlDeckView: View {
    @Bindable internal var camera: CameraController
    @State private var activeTab: ActiveDialTab = .shutter

    internal init(camera: CameraController) {
        self.camera = camera
    }

    internal var body: some View {
        VStack(spacing: 8) {
            // 1. 物理原生焦段切换栏 + 旁轴参考框线
            lensAndFramelineBar

            // 2. 当前拍摄模式的专属参数条（长曝光 / 曝光包围 / 对焦包围 / 像素位移 / 单帧曝光档位）
            modeSpecificSubPanel

            // 3. 手动参数页签栏 + 精密刻度滑轨
            manualParameterTabs
            activeParameterDial

            // 4. 五大核心拍摄模式切换条
            captureModeStrip
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(CameraTheme.deckBackground)
    }

    // MARK: - 1. 物理光学焦段 + 取景框线

    private var lensAndFramelineBar: some View {
        HStack(spacing: 6) {
            ForEach(camera.availableLenses) { lens in
                let selected = camera.activeLens == lens
                Button {
                    camera.activeLens = lens
                    CameraTheme.lightTick()
                } label: {
                    HStack(spacing: 3) {
                        Text(lens.displayTitle)
                            .font(.system(size: 12, weight: selected ? .bold : .medium, design: .monospaced))
                        if selected {
                            Text(lens.zoomLabel)
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .opacity(0.8)
                        }
                    }
                    .foregroundStyle(selected ? .black : .white)
                    .padding(.horizontal, selected ? 10 : 8)
                    .padding(.vertical, 5)
                    .background(selected ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                    .clipShape(Capsule())
                }
            }

            Spacer(minLength: 4)

            // 旁轴无损构图框线菜单
            Menu {
                ForEach(FramelineGuide.allCases) { guide in
                    Button {
                        camera.frameline = guide
                        CameraTheme.lightTick()
                    } label: {
                        Label(guide.title, systemImage: camera.frameline == guide ? "checkmark" : "viewfinder")
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 10, weight: .semibold))
                    Text(camera.frameline == .none ? "框线" : camera.frameline.title)
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(camera.frameline == .none ? CameraTheme.secondaryText : CameraTheme.amberAccent)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(CameraTheme.cardBackground)
                .clipShape(Capsule())
            }
        }
    }

    // MARK: - 2. 五大模式专属控制面板

    @ViewBuilder
    private var modeSpecificSubPanel: some View {
        switch camera.captureMode {
        case .single:
            HStack(spacing: 6) {
                ForEach(ExposureProgram.allCases) { prog in
                    let active = camera.exposureProgram == prog
                    Button {
                        camera.exposureProgram = prog
                        if prog == .isoPriority { activeTab = .iso }
                        if prog == .shutterPriority { activeTab = .shutter }
                        if prog == .auto { activeTab = .evBias }
                        CameraTheme.lightTick()
                    } label: {
                        Text(prog.badge)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(active ? .black : .white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(active ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                }

                Spacer()

                Toggle(isOn: $camera.ettrHighlightProtection) {
                    Text("ETTR 护高光")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(camera.ettrHighlightProtection ? CameraTheme.amberAccent : CameraTheme.secondaryText)
                }
                .toggleStyle(.button)
                .tint(CameraTheme.amberAccent)
                .controlSize(.mini)
            }

        case .longExposure:
            VStack(spacing: 5) {
                HStack(spacing: 5) {
                    ForEach(LongExposureStackMode.allCases) { mode in
                        let selected = camera.longExposure.stackMode == mode
                        Button {
                            camera.longExposure.stackMode = mode
                            CameraTheme.lightTick()
                        } label: {
                            Text(mode.title)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(selected ? .black : .white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(selected ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    Spacer()
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Button {
                            camera.longExposure.isLiveBulb.toggle()
                            CameraTheme.lightTick()
                        } label: {
                            Text("LIVE BULB 实时显影")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(camera.longExposure.isLiveBulb ? .white : CameraTheme.secondaryText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(camera.longExposure.isLiveBulb ? CameraTheme.alertRed : CameraTheme.cardBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }

                        ForEach(LongExposureSettings.presetDurations, id: \.self) { sec in
                            let selected = !camera.longExposure.isLiveBulb && abs(camera.longExposure.durationSeconds - sec) < 0.1
                            Button {
                                camera.longExposure.isLiveBulb = false
                                camera.longExposure.durationSeconds = sec
                                CameraTheme.lightTick()
                            } label: {
                                Text("\(Int(sec))s")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(selected ? .black : .white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(selected ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                }
            }

        case .exposureBracket:
            HStack(spacing: 6) {
                ForEach(ExposureBracketSettings.supportedCounts, id: \.self) { count in
                    let sel = camera.exposureBracket.frameCount == count
                    Button {
                        camera.exposureBracket.frameCount = count
                        CameraTheme.lightTick()
                    } label: {
                        Text("\(count)张")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(sel ? .black : .white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(sel ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                }

                Menu {
                    ForEach(ExposureBracketSettings.supportedSteps, id: \.self) { step in
                        Button(String(format: "步进 ±%.1f EV", step)) {
                            camera.exposureBracket.stepEV = step
                        }
                    }
                } label: {
                    Text(String(format: "±%.1f EV", camera.exposureBracket.stepEV))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(CameraTheme.amberAccent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(CameraTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }

                Spacer()

                Button {
                    camera.exposureBracket.delivery = (camera.exposureBracket.delivery == .merge16BitTIFF)
                        ? .rawSequenceFolder
                        : .merge16BitTIFF
                    CameraTheme.lightTick()
                } label: {
                    Text(camera.exposureBracket.delivery == .merge16BitTIFF ? "机内HDR 16-bit" : "存底片序列")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(CameraTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
            }

        case .focusBracket:
            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    Button {
                        camera.markCurrentFocusAsNearPointA()
                    } label: {
                        Text(String(format: "设近点A %.2f", camera.focusBracket.nearLensPosition))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(CameraTheme.amberAccent)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }

                    Image(systemName: "arrow.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(CameraTheme.secondaryText)

                    Button {
                        camera.markCurrentFocusAsFarPointB()
                    } label: {
                        Text(String(format: "设远点B %.2f", camera.focusBracket.farLensPosition))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(CameraTheme.amberAccent)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }

                    Spacer()

                    Text("共 \(camera.plannedFocusBracketPositions.count) 层")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(CameraTheme.levelGreen)
                }

                HStack(spacing: 6) {
                    ForEach(FocusStepDensity.allCases) { density in
                        let sel = camera.focusBracket.density == density
                        Button {
                            camera.focusBracket.density = density
                            CameraTheme.lightTick()
                        } label: {
                            Text(density.title)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(sel ? .black : .white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3.5)
                                .background(sel ? Color.white : CameraTheme.cardBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }

                    Spacer()

                    Button {
                        camera.focusBracket.compensateBreathing.toggle()
                        CameraTheme.lightTick()
                    } label: {
                        Text(camera.focusBracket.compensateBreathing ? "呼吸校正:开" : "呼吸校正:关")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(camera.focusBracket.compensateBreathing ? CameraTheme.amberAccent : CameraTheme.secondaryText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(CameraTheme.cardBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }

                    Button {
                        camera.focusBracket.delivery = (camera.focusBracket.delivery == .merge16BitTIFF)
                            ? .rawSequenceFolder
                            : .merge16BitTIFF
                        CameraTheme.lightTick()
                    } label: {
                        Text(camera.focusBracket.delivery == .merge16BitTIFF ? "合成TIFF" : "存序列")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(CameraTheme.cardBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
            }

        case .pixelShift:
            HStack(spacing: 6) {
                ForEach(PixelShiftSettings.supportedCounts, id: \.self) { count in
                    let sel = camera.pixelShift.frameCount == count
                    Button {
                        camera.pixelShift.frameCount = count
                        CameraTheme.lightTick()
                    } label: {
                        Text("\(count)帧")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(sel ? .black : .white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(sel ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                }

                ForEach(PixelShiftOutputScale.allCases) { scale in
                    let sel = camera.pixelShift.outputScale == scale
                    Button {
                        camera.pixelShift.outputScale = scale
                        CameraTheme.lightTick()
                    } label: {
                        Text(scale == .superRes2x ? "2× 超分" : "1× 真彩")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(sel ? .black : .white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(sel ? Color.white : CameraTheme.cardBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                }

                Spacer()

                Button {
                    camera.pixelShift.deghostingEnabled.toggle()
                    CameraTheme.lightTick()
                } label: {
                    Text(camera.pixelShift.deghostingEnabled ? "除鬼影:开" : "除鬼影:关")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(camera.pixelShift.deghostingEnabled ? CameraTheme.levelGreen : CameraTheme.secondaryText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(CameraTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }

    // MARK: - 3. 手动参数拨盘区

    private var manualParameterTabs: some View {
        HStack(spacing: 4) {
            ForEach(ActiveDialTab.allCases) { tab in
                let selected = activeTab == tab
                Button {
                    activeTab = tab
                    CameraTheme.lightTick()
                } label: {
                    Text(tab.title)
                        .font(.system(size: 11, weight: selected ? .bold : .medium))
                        .foregroundStyle(selected ? CameraTheme.amberAccent : CameraTheme.secondaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(selected ? CameraTheme.cardBackground : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }

    @ViewBuilder
    private var activeParameterDial: some View {
        switch activeTab {
        case .shutter:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ExposureScale.shutterStopsSeconds, id: \.self) { sec in
                        let sel = camera.exposureProgram.controlsShutter && abs(camera.manualShutterSeconds - sec) < sec * 0.08
                        Button {
                            if !camera.exposureProgram.controlsShutter {
                                camera.exposureProgram = .manual
                            }
                            camera.manualShutterSeconds = sec
                            CameraTheme.lightTick()
                        } label: {
                            Text(ExposureScale.formatShutter(sec))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(sel ? .black : .white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(sel ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
            }

        case .iso:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ExposureScale.isoStops, id: \.self) { iso in
                        let sel = camera.exposureProgram.controlsISO && abs(camera.manualISO - iso) < 2
                        Button {
                            if !camera.exposureProgram.controlsISO {
                                camera.exposureProgram = .isoPriority
                            }
                            camera.manualISO = iso
                            CameraTheme.lightTick()
                        } label: {
                            Text("\(Int(iso))")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(sel ? .black : .white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(sel ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
            }

        case .apertureND:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Text("物理 \(ExposureScale.formatFStop(camera.activeLens.nominalFNumber))")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(CameraTheme.secondaryText)
                        .padding(.horizontal, 6)

                    Button {
                        camera.aperture.captureDepthSidecar.toggle()
                        CameraTheme.lightTick()
                    } label: {
                        Text(camera.aperture.captureDepthSidecar ? "深度图附属:开" : "采集深度图")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(camera.aperture.captureDepthSidecar ? .black : .white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(camera.aperture.captureDepthSidecar ? CameraTheme.levelGreen : CameraTheme.cardBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }

                    ForEach(ElectronicND.allCases) { nd in
                        let sel = camera.aperture.electronicND == nd
                        Button {
                            camera.aperture.electronicND = nd
                            CameraTheme.lightTick()
                        } label: {
                            Text(nd.shortBadge)
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(sel ? .black : .white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(sel ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
            }

        case .focus:
            HStack(spacing: 8) {
                Button {
                    camera.isManualFocus.toggle()
                    if camera.isManualFocus {
                        camera.focusPeakingEnabled = true
                    }
                    CameraTheme.lightTick()
                } label: {
                    Text(camera.isManualFocus ? "MF" : "AF")
                        .font(.system(size: 11, weight: .heavy, design: .monospaced))
                        .foregroundStyle(camera.isManualFocus ? .black : .white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(camera.isManualFocus ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }

                Image(systemName: "camera.macro")
                    .font(.system(size: 11))
                    .foregroundStyle(CameraTheme.secondaryText)

                Slider(
                    value: Binding(
                        get: { Double(camera.manualLensPosition) },
                        set: { newVal in
                            if !camera.isManualFocus { camera.isManualFocus = true }
                            camera.manualLensPosition = Float(newVal)
                        }
                    ),
                    in: 0.0...1.0,
                    onEditingChanged: { editing in
                        camera.isAdjustingFocusSlider = editing
                    }
                )
                .tint(CameraTheme.amberAccent)

                Text("∞")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(CameraTheme.secondaryText)

                Text(String(format: "%.2f", camera.isManualFocus ? camera.manualLensPosition : camera.liveLensPosition))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(CameraTheme.amberAccent)
                    .frame(width: 34)
            }

        case .whiteBalance:
            HStack(spacing: 6) {
                Button {
                    camera.whiteBalance.isManual.toggle()
                    CameraTheme.lightTick()
                } label: {
                    Text(camera.whiteBalance.isManual ? "MWB" : "AWB")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(camera.whiteBalance.isManual ? .black : .white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(camera.whiteBalance.isManual ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }

                Button {
                    camera.lockGrayCardWhiteBalance()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "eyedropper.halffull")
                        Text("灰卡")
                    }
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(CameraTheme.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                }

                Slider(
                    value: Binding(
                        get: { Double(camera.whiteBalance.kelvin) },
                        set: { val in
                            camera.whiteBalance.isManual = true
                            camera.whiteBalance.kelvin = Float(val)
                        }
                    ),
                    in: 2400...9500,
                    step: 50
                )
                .tint(CameraTheme.amberAccent)

                Text("\(Int(camera.whiteBalance.kelvin))K")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(CameraTheme.amberAccent)
                    .frame(width: 48, alignment: .trailing)
            }

        case .evBias:
            HStack(spacing: 8) {
                Button {
                    camera.exposureBiasEV = 0
                    CameraTheme.lightTick()
                } label: {
                    Text("归零")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(CameraTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }

                Slider(
                    value: Binding(
                        get: { Double(camera.exposureBiasEV) },
                        set: { val in
                            if camera.exposureProgram == .manual {
                                camera.exposureProgram = .isoPriority
                            }
                            camera.exposureBiasEV = Float(val)
                        }
                    ),
                    in: -3.0...3.0,
                    step: 0.1
                )
                .tint(CameraTheme.amberAccent)

                Text(ExposureScale.formatEV(camera.exposureBiasEV))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(CameraTheme.amberAccent)
                    .frame(width: 62, alignment: .trailing)
            }
        }
    }

    // MARK: - 4. 五大核心拍摄模式条

    private var captureModeStrip: some View {
        HStack(spacing: 4) {
            ForEach(CaptureMode.allCases) { mode in
                let selected = camera.captureMode == mode
                Button {
                    camera.captureMode = mode
                    if mode == .focusBracket {
                        activeTab = .focus
                        camera.focusPeakingEnabled = true
                    }
                    CameraTheme.lightTick()
                } label: {
                    Text(mode.title)
                        .font(.system(size: 11, weight: selected ? .heavy : .medium))
                        .foregroundStyle(selected ? CameraTheme.amberAccent : Color.white.opacity(0.65))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                }
            }
        }
    }
}
