import SwiftUI

/// 精密机械刻度滚轮（单手横滑阻尼步进 + 左侧 AUTO/AF 快捷切换 + 中央琥珀游标指针）
internal struct PrecisionTickWheel: View {
    private let items: [String]
    private let selectedIndex: Int
    private let autoLabel: String
    private let isAutoActive: Bool
    private let onToggleAuto: () -> Void
    private let onSelectIndex: (Int) -> Void
    private let onEditingChanged: (Bool) -> Void

    private let itemWidth: CGFloat = 38
    private let stepWidth: CGFloat = 30

    @State private var isDragging: Bool = false
    @State private var dragStartIndex: Int = 0
    @State private var lastEmittedIndex: Int = 0
    @State private var dragTranslationX: CGFloat = 0

    internal init(
        items: [String],
        selectedIndex: Int,
        autoLabel: String,
        isAutoActive: Bool,
        onToggleAuto: @escaping () -> Void,
        onSelectIndex: @escaping (Int) -> Void,
        onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.items = items
        self.selectedIndex = selectedIndex
        self.autoLabel = autoLabel
        self.isAutoActive = isAutoActive
        self.onToggleAuto = onToggleAuto
        self.onSelectIndex = onSelectIndex
        self.onEditingChanged = onEditingChanged
    }

    private var clampedSelectedIndex: Int {
        guard !items.isEmpty else { return 0 }
        return min(max(selectedIndex, 0), items.count - 1)
    }

    private var activeVisualIndex: CGFloat {
        guard !items.isEmpty else { return 0 }
        let maxIdx = CGFloat(items.count - 1)
        if isDragging {
            let deltaSteps = -dragTranslationX / stepWidth
            return min(max(CGFloat(dragStartIndex) + deltaSteps, 0), maxIdx)
        }
        return CGFloat(clampedSelectedIndex)
    }

    internal var body: some View {
        HStack(spacing: 0) {
            autoToggleButton
                .padding(.leading, 6)
                .padding(.trailing, 4)
                .zIndex(1)

            Rectangle()
                .fill(CameraTheme.subtleStroke)
                .frame(width: 0.8, height: 30)

            scrubbingViewport
        }
        .frame(height: 50)
        .background(Color.black.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(CameraTheme.subtleStroke, lineWidth: 0.8)
        )
    }

    private var autoToggleButton: some View {
        Button {
            CameraTheme.lightTick()
            onToggleAuto()
        } label: {
            Text(autoLabel)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(isAutoActive ? CameraTheme.amberAccent : Color.white.opacity(0.75))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 9)
                .frame(minWidth: 44)
                .frame(height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isAutoActive ? CameraTheme.amberSurface : CameraTheme.surfaceFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(isAutoActive ? CameraTheme.amberAccent : CameraTheme.subtleStroke, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private var scrubbingViewport: some View {
        GeometryReader { proxy in
            let viewportWidth = proxy.size.width
            let trackOffsetX = viewportWidth * 0.5 - (activeVisualIndex + 0.5) * itemWidth

            ZStack {
                HStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { index, label in
                        tickCell(index: index, label: label)
                    }
                }
                .frame(width: CGFloat(max(items.count, 1)) * itemWidth, height: 50, alignment: .leading)
                .offset(x: trackOffsetX)
                .frame(width: viewportWidth, height: 50, alignment: .leading)
                .animation(isDragging ? nil : .easeOut(duration: 0.16), value: clampedSelectedIndex)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.14),
                            .init(color: .black, location: 0.86),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )

                // 中央固定 2pt 琥珀基准游标线
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(CameraTheme.amberAccent.opacity(0.85))
                        .frame(width: 2, height: 4)
                    Spacer(minLength: 0)
                    Rectangle()
                        .fill(CameraTheme.amberAccent)
                        .frame(width: 2, height: 22)
                        .shadow(color: CameraTheme.amberAccent.opacity(0.45), radius: 2, y: 0)
                }
                .padding(.vertical, 3)
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        guard !items.isEmpty else { return }
                        if !isDragging {
                            isDragging = true
                            dragStartIndex = clampedSelectedIndex
                            lastEmittedIndex = clampedSelectedIndex
                            onEditingChanged(true)
                        }
                        dragTranslationX = value.translation.width
                        let deltaSteps = Int((-value.translation.width / stepWidth).rounded())
                        let nextIdx = min(max(dragStartIndex + deltaSteps, 0), items.count - 1)
                        if nextIdx != lastEmittedIndex {
                            lastEmittedIndex = nextIdx
                            CameraTheme.detentTick()
                            onSelectIndex(nextIdx)
                        }
                    }
                    .onEnded { _ in
                        guard isDragging else { return }
                        isDragging = false
                        dragTranslationX = 0
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 50)
        .clipped()
    }

    private func tickCell(index: Int, label: String) -> some View {
        let highlightedIndex = isDragging ? lastEmittedIndex : clampedSelectedIndex
        let isSelected = index == highlightedIndex
        let hasTrailingHalfTick = index < items.count - 1

        return ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                Text(label)
                    .font(.system(size: 9.5, weight: isSelected ? .bold : .medium, design: .monospaced))
                    .foregroundStyle(
                        isSelected
                            ? (isAutoActive ? Color.white.opacity(0.85) : CameraTheme.amberAccent)
                            : Color.white.opacity(0.55)
                    )
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.top, 7)

                Spacer(minLength: 2)

                Capsule(style: .continuous)
                    .fill(
                        isSelected
                            ? (isAutoActive ? Color.white.opacity(0.75) : CameraTheme.amberAccent)
                            : Color.white.opacity(0.38)
                    )
                    .frame(width: isSelected ? 1.8 : 1.0, height: isSelected ? 15 : 10)
                    .padding(.bottom, 6)
            }
            .frame(width: itemWidth, height: 50)

            if hasTrailingHalfTick {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.22))
                    .frame(width: 1.0, height: 6)
                    .padding(.bottom, 6)
                    .offset(x: itemWidth * 0.5)
            }
        }
        .frame(width: itemWidth, height: 50)
        .contentShape(Rectangle())
        .onTapGesture {
            guard index >= 0 && index < items.count else { return }
            CameraTheme.detentTick()
            onSelectIndex(index)
        }
    }
}

/// 对焦包围双点 A-B 精密标定轨道（实时展示近密远疏采样点 + 拖动即唤起峰值与 2.5× 放大镜）
internal struct FocusBracketDualRailView: View {
    private enum DragHandle {
        case nearA
        case farB
    }

    private let camera: CameraController
    private let handleWidth: CGFloat = 24
    private let handleHeight: CGFloat = 28
    private let railHeight: CGFloat = 38

    @State private var activeHandle: DragHandle?
    @State private var dragStartPosition: Float = 0
    @State private var lastHapticPosition: Float = 0

    internal init(camera: CameraController) {
        self.camera = camera
    }

    internal var body: some View {
        let plannedPositions = camera.plannedFocusBracketPositions

        VStack(spacing: 8) {
            headerRow(layerCount: plannedPositions.count)
            interactiveRail(plannedPositions: plannedPositions)
            controlsRow
        }
    }

    private func headerRow(layerCount: Int) -> some View {
        HStack(spacing: 6) {
            Text(String(format: "近点 A: %.2f", camera.focusBracket.nearLensPosition))
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.88))

            Spacer(minLength: 4)

            Text("近密远疏 · 共 \(layerCount) 层")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(CameraTheme.levelGreen)

            Spacer(minLength: 4)

            Text(String(format: "远点 B: %.2f", camera.focusBracket.farLensPosition))
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.88))
        }
    }

    private func interactiveRail(plannedPositions: [Float]) -> some View {
        GeometryReader { proxy in
            let inset = handleWidth * 0.5
            let usableWidth = max(proxy.size.width - handleWidth, 1)
            let nearX = inset + CGFloat(min(max(camera.focusBracket.nearLensPosition, 0), 1)) * usableWidth
            let farX = inset + CGFloat(min(max(camera.focusBracket.farLensPosition, 0), 1)) * usableWidth
            let rangeWidth = max(farX - nearX, 0)

            ZStack(alignment: .leading) {
                // 轨道暗色底壳
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.black.opacity(0.55))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(CameraTheme.subtleStroke, lineWidth: 0.8)
                    )

                // 底层导轨槽线
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.14))
                    .frame(width: usableWidth, height: 3)
                    .offset(x: inset)

                // A-B 琥珀激活区间
                Capsule(style: .continuous)
                    .fill(CameraTheme.amberAccent.opacity(0.82))
                    .frame(width: rangeWidth, height: 5)
                    .offset(x: nearX)

                // 每一个近密远疏规划采样点（4pt 纯白圆点）
                ForEach(Array(plannedPositions.enumerated()), id: \.offset) { _, pos in
                    let dotX = inset + CGFloat(min(max(pos, 0), 1)) * usableWidth
                    Circle()
                        .fill(Color.white)
                        .frame(width: 4, height: 4)
                        .shadow(color: Color.black.opacity(0.65), radius: 1, y: 0)
                        .offset(x: dotX - 2)
                        .allowsHitTesting(false)
                }

                // 近点 A 滑块
                handleBadge(title: "A", isActive: activeHandle == .nearA)
                    .frame(width: handleWidth, height: railHeight)
                    .contentShape(Rectangle())
                    .gesture(makeHandleDragGesture(for: .nearA, usableWidth: usableWidth))
                    .offset(x: nearX - handleWidth * 0.5)
                    .zIndex(activeHandle == .nearA ? 2 : 1)

                // 远点 B 滑块
                handleBadge(title: "B", isActive: activeHandle == .farB)
                    .frame(width: handleWidth, height: railHeight)
                    .contentShape(Rectangle())
                    .gesture(makeHandleDragGesture(for: .farB, usableWidth: usableWidth))
                    .offset(x: farX - handleWidth * 0.5)
                    .zIndex(activeHandle == .farB ? 2 : 1)
            }
            .frame(height: railHeight)
            .coordinateSpace(name: "focusRail")
        }
        .frame(height: railHeight)
    }

    private func handleBadge(title: String, isActive: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(CameraTheme.amberAccent)
                .frame(width: handleWidth, height: handleHeight)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(isActive ? Color.white : Color.black.opacity(0.35), lineWidth: isActive ? 1.4 : 0.8)
                )
                .shadow(color: Color.black.opacity(0.45), radius: 3, y: 1)

            Text(title)
                .font(.system(size: 11.5, weight: .heavy, design: .monospaced))
                .foregroundStyle(Color.black)
        }
        .scaleEffect(isActive ? 1.07 : 1.0)
        .animation(.easeOut(duration: 0.12), value: isActive)
    }

    private func makeHandleDragGesture(for handle: DragHandle, usableWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("focusRail"))
            .onChanged { value in
                if activeHandle != handle {
                    activeHandle = handle
                    let initialPos = handle == .nearA
                        ? camera.focusBracket.nearLensPosition
                        : camera.focusBracket.farLensPosition
                    dragStartPosition = initialPos
                    lastHapticPosition = initialPos
                    camera.isManualFocus = true
                    camera.focusPeakingEnabled = true
                    camera.isAdjustingFocusSlider = true
                }

                let delta = Float(value.translation.width / usableWidth)
                let rawTarget = dragStartPosition + delta
                let clampedTarget: Float

                switch handle {
                case .nearA:
                    let upperBound = max(0.02, min(camera.focusBracket.farLensPosition - 0.05, 0.98))
                    clampedTarget = min(max(rawTarget, 0.02), upperBound)
                    camera.focusBracket.nearLensPosition = clampedTarget
                case .farB:
                    let lowerBound = min(0.98, max(camera.focusBracket.nearLensPosition + 0.05, 0.02))
                    clampedTarget = min(max(rawTarget, lowerBound), 0.98)
                    camera.focusBracket.farLensPosition = clampedTarget
                }

                camera.manualLensPosition = clampedTarget

                if abs(clampedTarget - lastHapticPosition) >= 0.02 {
                    lastHapticPosition = clampedTarget
                    CameraTheme.detentTick()
                }
            }
            .onEnded { _ in
                activeHandle = nil
                camera.isAdjustingFocusSlider = false
            }
    }

    private var controlsRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                ForEach(FocusStepDensity.allCases) { density in
                    let isSelected = camera.focusBracket.density == density
                    Button {
                        CameraTheme.lightTick()
                        camera.focusBracket.density = density
                    } label: {
                        Text(Self.shortDensityLabel(for: density))
                            .font(.system(size: 10.5, weight: isSelected ? .bold : .medium))
                            .foregroundStyle(isSelected ? CameraTheme.amberAccent : Color.white.opacity(0.75))
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? CameraTheme.amberSurface : CameraTheme.surfaceFill)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(isSelected ? CameraTheme.amberAccent : CameraTheme.subtleStroke, lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 4)

            Button {
                CameraTheme.lightTick()
                camera.focusBracket.compensateBreathing.toggle()
            } label: {
                let enabled = camera.focusBracket.compensateBreathing
                Text("呼吸校正")
                    .font(.system(size: 10.5, weight: enabled ? .bold : .medium))
                    .foregroundStyle(enabled ? CameraTheme.amberAccent : Color.white.opacity(0.68))
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(enabled ? CameraTheme.amberSurface : CameraTheme.surfaceFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(enabled ? CameraTheme.amberAccent : CameraTheme.subtleStroke, lineWidth: 0.8)
                    )
            }
            .buttonStyle(.plain)

            Button {
                CameraTheme.lightTick()
                camera.focusBracket.delivery = (camera.focusBracket.delivery == .merge16BitTIFF)
                    ? .rawSequenceFolder
                    : .merge16BitTIFF
            } label: {
                let isMerge = camera.focusBracket.delivery == .merge16BitTIFF
                Text(isMerge ? "合成TIFF" : "存序列")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(isMerge ? CameraTheme.amberAccent : Color.white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isMerge ? CameraTheme.amberSurface : CameraTheme.surfaceStrong)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(isMerge ? CameraTheme.amberAccent : CameraTheme.subtleStroke, lineWidth: 0.8)
                    )
            }
            .buttonStyle(.plain)
        }
    }

    private static func shortDensityLabel(for density: FocusStepDensity) -> String {
        switch density {
        case .fine: return "精细"
        case .standard: return "标准"
        case .fast: return "快速"
        }
    }
}
