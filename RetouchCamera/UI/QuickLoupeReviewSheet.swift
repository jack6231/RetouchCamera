import CoreGraphics
import Foundation
import ImageIO
import RetouchImaging
import RetouchModel
import SwiftUI
import UIKit

/// 解码后的验片位图与高光/死黑截断分析结果
internal struct DecodedNegativeInspection: @unchecked Sendable {
    internal let image: CGImage
    internal let clipOverlayImage: CGImage?
    internal let highlightClippedRatio: Float
    internal let shadowCrushedRatio: Float
    internal let exifOrientation: UInt32

    internal init(
        image: CGImage,
        clipOverlayImage: CGImage?,
        highlightClippedRatio: Float,
        shadowCrushedRatio: Float,
        exifOrientation: UInt32
    ) {
        self.image = image
        self.clipOverlayImage = clipOverlayImage
        self.highlightClippedRatio = highlightClippedRatio
        self.shadowCrushedRatio = shadowCrushedRatio
        self.exifOrientation = exifOrientation
    }
}

/// 拍后极速 100% 像素级验片与 XMP 初筛页（纯粹验片选片，零修图滑块，后期交由 RetouchStudio）
internal struct QuickLoupeReviewSheet: View {
    @Bindable internal var store: NegativeStore
    @Environment(\.dismiss) private var dismiss: DismissAction

    @State private var selectedID: UUID?
    @State private var inspection: DecodedNegativeInspection?
    @State private var isDecoding: Bool = false
    @State private var isZoomed100Percent: Bool = false
    @State private var clipCheckEnabled: Bool = false
    @State private var panOffset: CGSize = .zero
    @State private var dragBaseOffset: CGSize = .zero
    @State private var showDeleteConfirmation: Bool = false
    @State private var filmstripThumbnails: [UUID: CGImage] = [:]

    internal init(store: NegativeStore, initialNegativeID: UUID? = nil) {
        self.store = store
        self._selectedID = State(initialValue: initialNegativeID ?? store.recentNegatives.first?.id)
    }

    internal var body: some View {
        VStack(spacing: 0) {
            topHeaderBar

            if let selected = selectedNegative {
                loupeViewport(for: selected)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                VStack(spacing: 10) {
                    metadataReadoutCard(for: selected)
                    xmpCullingBar(for: selected)
                    handoffActionBar(for: selected)

                    if store.recentNegatives.count > 1 {
                        filmstripBar(selectedID: selected.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 12)
                .background(CameraTheme.deckBackground)
            } else {
                emptyNegativesPlaceholder
            }
        }
        .background(CameraTheme.bodyBackground.ignoresSafeArea())
        .task(id: selectedNegative?.fileURL) {
            await loadSelectedNegativeImage()
        }
        .task(id: store.recentNegatives.map(\.id)) {
            await loadMissingFilmstripThumbnails()
        }
        .confirmationDialog(
            "删除这张废片及附属 XMP / 深度图文件？",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("删除废片", role: .destructive) {
                performDeleteSelected()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作会从存储目录彻底移除原片、同名 .xmp 与附属深度图/序列包。")
        }
    }

    // MARK: - Selection Resolution

    private var selectedNegative: CapturedNegative? {
        if let selectedID, let found = store.recentNegatives.first(where: { $0.id == selectedID }) {
            return found
        }
        return store.recentNegatives.first
    }

    private var selectedIndexText: String {
        guard let selected = selectedNegative,
              let index = store.recentNegatives.firstIndex(where: { $0.id == selected.id }) else {
            return "0/0"
        }
        return "\(index + 1)/\(store.recentNegatives.count)"
    }

    // MARK: - Top Header Bar

    private var topHeaderBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text("极速验片")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)

                if !store.recentNegatives.isEmpty {
                    Text(selectedIndexText)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(CameraTheme.secondaryText)
                }
            }

            Spacer()

            if selectedNegative != nil {
                Button {
                    toggleZoom100Percent()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: isZoomed100Percent ? "arrow.down.right.and.arrow.up.left" : "1.magnifyingglass")
                            .font(.system(size: 10, weight: .bold))
                        Text("1:1 100%")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(isZoomed100Percent ? .black : .white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(isZoomed100Percent ? CameraTheme.amberAccent : CameraTheme.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    clipCheckEnabled.toggle()
                    CameraTheme.lightTick()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text("CLIP CHECK")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(clipCheckEnabled ? .white : CameraTheme.secondaryText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(clipCheckEnabled ? CameraTheme.alertRed : CameraTheme.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(CameraTheme.secondaryText)
            }
            .buttonStyle(.plain)
            .padding(.leading, 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(CameraTheme.deckBackground)
    }

    // MARK: - Main 100% Pixel Loupe & Clipping Blink Viewport

    private func loupeViewport(for selected: CapturedNegative) -> some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                if let inspection {
                    let orient = Self.mapExifOrientation(inspection.exifOrientation)
                    let pixelW = CGFloat(orient.swapsDimensions ? inspection.image.height : inspection.image.width)
                    let pixelH = CGFloat(orient.swapsDimensions ? inspection.image.width : inspection.image.height)
                    let targetSize = computeDisplaySize(
                        pixelWidth: max(pixelW, 1),
                        pixelHeight: max(pixelH, 1),
                        viewportSize: geo.size,
                        zoomed100: isZoomed100Percent
                    )
                    let effectiveOffset = isZoomed100Percent
                        ? Self.clampOffset(panOffset, contentSize: targetSize, viewportSize: geo.size)
                        : .zero

                    ZStack {
                        Image(decorative: inspection.image, scale: 1.0, orientation: orient.orientation)
                            .resizable()
                            .interpolation(isZoomed100Percent ? .none : .high)
                            .frame(width: targetSize.width, height: targetSize.height)

                        if clipCheckEnabled, let clipMask = inspection.clipOverlayImage {
                            TimelineView(.periodic(from: .now, by: 0.45)) { timeline in
                                let step = Int(timeline.date.timeIntervalSinceReferenceDate / 0.45)
                                let visiblePhase = (step % 2) == 0
                                Image(decorative: clipMask, scale: 1.0, orientation: orient.orientation)
                                    .resizable()
                                    .interpolation(.none)
                                    .frame(width: targetSize.width, height: targetSize.height)
                                    .opacity(visiblePhase ? 0.92 : 0.16)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .offset(effectiveOffset)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        toggleZoom100Percent()
                    }
                    .gesture(
                        DragGesture(minimumDistance: isZoomed100Percent ? 2 : 10000)
                            .onChanged { value in
                                guard isZoomed100Percent else { return }
                                let proposed = CGSize(
                                    width: dragBaseOffset.width + value.translation.width,
                                    height: dragBaseOffset.height + value.translation.height
                                )
                                panOffset = Self.clampOffset(proposed, contentSize: targetSize, viewportSize: geo.size)
                            }
                            .onEnded { value in
                                guard isZoomed100Percent else { return }
                                let proposed = CGSize(
                                    width: dragBaseOffset.width + value.translation.width,
                                    height: dragBaseOffset.height + value.translation.height
                                )
                                let clamped = Self.clampOffset(proposed, contentSize: targetSize, viewportSize: geo.size)
                                panOffset = clamped
                                dragBaseOffset = clamped
                            }
                    )
                } else if isDecoding {
                    VStack(spacing: 8) {
                        ProgressView()
                            .tint(CameraTheme.amberAccent)
                        Text("正在解码 \(selected.formatBadge) 原始像素…")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(CameraTheme.secondaryText)
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.system(size: 24))
                            .foregroundStyle(CameraTheme.secondaryText)
                        Text("无法读取底片像素")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(CameraTheme.secondaryText)
                    }
                }

                // 视窗角落状态浮标（100% 合焦拖动提示 + 过曝/死黑比例）
                VStack {
                    HStack {
                        if isZoomed100Percent {
                            Text("1:1 像素级合焦检查 · 单指拖动平移 / 双击复位")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(CameraTheme.amberAccent)
                                .clipShape(Capsule())
                        }
                        Spacer()
                        if clipCheckEnabled, let inspection {
                            HStack(spacing: 8) {
                                HStack(spacing: 3) {
                                    Circle().fill(CameraTheme.alertRed).frame(width: 6, height: 6)
                                    Text(String(format: "高光 %.1f%%", inspection.highlightClippedRatio * 100.0))
                                }
                                HStack(spacing: 3) {
                                    Circle().fill(Color(red: 0.16, green: 0.65, blue: 1.0)).frame(width: 6, height: 6)
                                    Text(String(format: "死黑 %.1f%%", inspection.shadowCrushedRatio * 100.0))
                                }
                            }
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.78))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(CameraTheme.subtleStroke, lineWidth: 0.8))
                        }
                    }
                    .padding(10)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Technical Metadata Readout Bar

    private func metadataReadoutCard(for item: CapturedNegative) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(item.fileURL.lastPathComponent)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                metadataPill(text: item.formatBadge, foreground: .black, background: CameraTheme.amberAccent)
                metadataPill(text: item.summary.mode.shortTag, foreground: CameraTheme.amberAccent, background: CameraTheme.bodyBackground)

                if item.depthSidecarURL != nil {
                    metadataPill(text: "DEPTH", foreground: .black, background: CameraTheme.levelGreen)
                }
                if item.sequenceFolderURL != nil {
                    metadataPill(text: "SEQ 序列", foreground: .white, background: Color.white.opacity(0.2))
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                Text(item.resolutionMegapixelsText)
                Text("·")
                Text("\(item.bitsPerComponent)-bit")
                Text("·")
                Text(item.fileSizeText)
                Spacer(minLength: 0)
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(CameraTheme.secondaryText)

            HStack(spacing: 10) {
                Text("\(item.summary.lensMM)mm \(ExposureScale.formatFStop(item.summary.fNumber))")
                Text(ExposureScale.formatShutter(item.summary.shutterSeconds))
                Text(ExposureScale.formatISO(item.summary.iso))
                Text("\(item.summary.kelvin)K")
                Text("\(item.summary.mergedFrameCount)帧合成")
                    .foregroundStyle(item.summary.mergedFrameCount > 1 ? CameraTheme.amberAccent : CameraTheme.secondaryText)
                Spacer(minLength: 0)
            }
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(Color.white.opacity(0.88))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(CameraTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(CameraTheme.subtleStroke, lineWidth: 0.8)
        )
    }

    private func metadataPill(text: String, foreground: Color, background: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .heavy, design: .monospaced))
            .foregroundStyle(foreground)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(background)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    // MARK: - XMP Culling Bar (0...5 Stars + 5 Color Labels + Delete Reject)

    private func xmpCullingBar(for item: CapturedNegative) -> some View {
        HStack(spacing: 8) {
            // 星级 0...5 ★（点已选星级或 0 归零，直接写回 XMP）
            HStack(spacing: 3) {
                Button {
                    store.updateRating(0, for: item.id)
                    CameraTheme.lightTick()
                } label: {
                    Text("0")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(item.rating == 0 ? .black : CameraTheme.secondaryText)
                        .frame(width: 18, height: 22)
                        .background(item.rating == 0 ? Color.white.opacity(0.85) : CameraTheme.bodyBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)

                ForEach(1...5, id: \.self) { star in
                    Button {
                        let nextRating = (item.rating == star) ? 0 : star
                        store.updateRating(nextRating, for: item.id)
                        CameraTheme.lightTick()
                    } label: {
                        Image(systemName: star <= item.rating ? "star.fill" : "star")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(star <= item.rating ? CameraTheme.amberAccent : Color.white.opacity(0.32))
                            .frame(width: 22, height: 26)
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()
                .frame(height: 18)
                .overlay(CameraTheme.subtleStroke)

            // Lightroom / RetouchStudio 互通五色色标
            HStack(spacing: 6) {
                ForEach(ColorLabel.allCases) { label in
                    let isSelected = item.colorLabel == label
                    Button {
                        let nextLabel: ColorLabel? = isSelected ? nil : label
                        store.updateColorLabel(nextLabel, for: item.id)
                        CameraTheme.lightTick()
                    } label: {
                        Circle()
                            .fill(label.color)
                            .frame(width: 16, height: 16)
                            .overlay(
                                Circle()
                                    .stroke(Color.white, lineWidth: isSelected ? 2.2 : 0)
                                    .padding(-2)
                            )
                            .scaleEffect(isSelected ? 1.12 : 0.95)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(label.title)
                }
            }

            Spacer(minLength: 2)

            // 废片当场删除
            Button {
                CameraTheme.lightTick()
                showDeleteConfirmation = true
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .bold))
                    Text("删除废片")
                        .font(.system(size: 11, weight: .bold))
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(CameraTheme.alertRed)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(CameraTheme.alertRed.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(CameraTheme.alertRed.opacity(0.45), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(CameraTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Primary RetouchStudio Handoff Bar

    private func handoffActionBar(for item: CapturedNegative) -> some View {
        VStack(spacing: 6) {
            if store.isUsingSharedFolder {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(CameraTheme.levelGreen)
                    Text("已直写共享目录，打开 RS 即可直接修图")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CameraTheme.levelGreen)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(CameraTheme.levelGreen.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(CameraTheme.levelGreen.opacity(0.35), lineWidth: 0.8)
                )
            }

            ShareLink(
                item: item.fileURL,
                preview: SharePreview(item.fileURL.lastPathComponent)
            ) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.forward.app.fill")
                        .font(.system(size: 14, weight: .bold))
                    Text("发送至 RetouchStudio 精修")
                        .font(.system(size: 14, weight: .heavy))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(CameraTheme.amberAccent)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Bottom Horizontal Filmstrip

    private func filmstripBar(selectedID currentID: UUID) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(store.recentNegatives) { item in
                    let isSelected = item.id == currentID
                    Button {
                        if selectedID != item.id {
                            selectedID = item.id
                            resetZoomState()
                            CameraTheme.lightTick()
                        }
                    } label: {
                        ZStack(alignment: .bottomLeading) {
                            ZStack {
                                CameraTheme.cardBackground
                                if let thumb = filmstripThumbnails[item.id] {
                                    Image(decorative: thumb, scale: 1.0)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 52, height: 52)
                                        .clipped()
                                } else {
                                    Image(systemName: "photo")
                                        .font(.system(size: 14))
                                        .foregroundStyle(CameraTheme.secondaryText)
                                }
                            }
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(
                                        isSelected ? CameraTheme.amberAccent : CameraTheme.subtleStroke,
                                        lineWidth: isSelected ? 2.0 : 0.8
                                    )
                            )

                            HStack(spacing: 3) {
                                if let label = item.colorLabel {
                                    Circle()
                                        .fill(label.color)
                                        .frame(width: 7, height: 7)
                                }
                                if item.rating > 0 {
                                    Text("★\(item.rating)")
                                        .font(.system(size: 8, weight: .heavy, design: .monospaced))
                                        .foregroundStyle(CameraTheme.amberAccent)
                                }
                            }
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(
                                (item.colorLabel != nil || item.rating > 0)
                                    ? Color.black.opacity(0.72)
                                    : Color.clear
                            )
                            .clipShape(Capsule())
                            .padding(3)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Empty State

    private var emptyNegativesPlaceholder: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "camera.aperture")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(CameraTheme.secondaryText)
            Text("当前目录暂无已拍摄的数字底片")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
            Text("按下快门采集 DNG 或 16-bit TIFF 后，可在此执行 1:1 像素级合焦检查与 XMP 星级初筛。")
                .font(.system(size: 12))
                .foregroundStyle(CameraTheme.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Actions & Geometry Helpers

    private func toggleZoom100Percent() {
        withAnimation(.easeInOut(duration: 0.18)) {
            isZoomed100Percent.toggle()
            if !isZoomed100Percent {
                panOffset = .zero
                dragBaseOffset = .zero
            }
        }
        CameraTheme.lightTick()
    }

    private func resetZoomState() {
        isZoomed100Percent = false
        panOffset = .zero
        dragBaseOffset = .zero
    }

    private func performDeleteSelected() {
        guard let current = selectedNegative else { return }
        let items = store.recentNegatives
        var nextSelection: UUID?
        if let idx = items.firstIndex(where: { $0.id == current.id }) {
            if idx + 1 < items.count {
                nextSelection = items[idx + 1].id
            } else if idx > 0 {
                nextSelection = items[idx - 1].id
            }
        }
        filmstripThumbnails.removeValue(forKey: current.id)
        store.deleteNegative(id: current.id)
        selectedID = nextSelection
        resetZoomState()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func computeDisplaySize(
        pixelWidth: CGFloat,
        pixelHeight: CGFloat,
        viewportSize: CGSize,
        zoomed100: Bool
    ) -> CGSize {
        let safeViewW = max(viewportSize.width, 1)
        let safeViewH = max(viewportSize.height, 1)
        let fitScale = min(safeViewW / pixelWidth, safeViewH / pixelHeight)
        let fitSize = CGSize(width: pixelWidth * fitScale, height: pixelHeight * fitScale)
        if !zoomed100 {
            return fitSize
        }
        // 1:1 像素级检查：1 图像像素对应 1 pt（小尺寸测试图保底放大至 2.2× 视窗便于逐像素查验）
        let minZoomScale = fitScale * 2.2
        let pixelScale = max(1.0, minZoomScale)
        return CGSize(width: pixelWidth * pixelScale, height: pixelHeight * pixelScale)
    }

    private static func clampOffset(_ proposed: CGSize, contentSize: CGSize, viewportSize: CGSize) -> CGSize {
        let maxX = max((contentSize.width - viewportSize.width) * 0.5, 0)
        let maxY = max((contentSize.height - viewportSize.height) * 0.5, 0)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }

    private static func mapExifOrientation(_ exif: UInt32) -> (orientation: Image.Orientation, swapsDimensions: Bool) {
        switch exif {
        case 2: return (.upMirrored, false)
        case 3: return (.down, false)
        case 4: return (.downMirrored, false)
        case 5: return (.leftMirrored, true)
        case 6: return (.right, true)
        case 7: return (.rightMirrored, true)
        case 8: return (.left, true)
        default: return (.up, false)
        }
    }

    // MARK: - Async Decoding & Clipping Mask Generation

    private func loadSelectedNegativeImage() async {
        guard let url = selectedNegative?.fileURL else {
            inspection = nil
            isDecoding = false
            return
        }
        isDecoding = true
        let result = await Task.detached(priority: .userInitiated) {
            Self.decodeFullInspection(at: url)
        }.value
        guard !Task.isCancelled else { return }
        inspection = result
        isDecoding = false
    }

    private func loadMissingFilmstripThumbnails() async {
        let items = store.recentNegatives
        for item in items where filmstripThumbnails[item.id] == nil {
            let url = item.fileURL
            let itemID = item.id
            let thumb = await Task.detached(priority: .utility) {
                Self.decodeSmallThumbnail(at: url, maxPixelSize: 140)
            }.value
            if Task.isCancelled { return }
            if let thumb {
                filmstripThumbnails[itemID] = thumb
            }
        }
    }

    private nonisolated static func decodeFullInspection(at url: URL) -> DecodedNegativeInspection? {
        let ext = url.pathExtension.lowercased()
        var cgImage: CGImage?
        var orientation: UInt32 = 1

        if (ext == "tif" || ext == "tiff"), let decodedTIFF = TIFFCodec.decode(url) {
            cgImage = decodedTIFF.image
            orientation = decodedTIFF.orientation
        } else if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                if let rawOrient = props[kCGImagePropertyOrientation] as? UInt32 {
                    orientation = rawOrient
                } else if let intOrient = props[kCGImagePropertyOrientation] as? Int, intOrient > 0 {
                    orientation = UInt32(intOrient)
                }
            }
            let decodeOptions: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true
            ]
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary)
        }

        guard let resolvedImage = cgImage else {
            return nil
        }

        let clipResult = buildClippingMask(from: resolvedImage)
        return DecodedNegativeInspection(
            image: resolvedImage,
            clipOverlayImage: clipResult.maskImage,
            highlightClippedRatio: clipResult.highlightRatio,
            shadowCrushedRatio: clipResult.shadowRatio,
            exifOrientation: orientation
        )
    }

    private nonisolated static func buildClippingMask(
        from image: CGImage
    ) -> (maskImage: CGImage?, highlightRatio: Float, shadowRatio: Float) {
        let srcW = max(image.width, 1)
        let srcH = max(image.height, 1)
        let maxDim = 640
        let scale = min(Double(maxDim) / Double(max(srcW, srcH)), 1.0)
        let w = max(Int((Double(srcW) * scale).rounded()), 1)
        let h = max(Int((Double(srcH) * scale).rounded()), 1)
        let bytesPerRow = w * 4

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let sampleCtx = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let maskCtx = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let srcPtr = sampleCtx.data,
              let dstPtr = maskCtx.data else {
            return (nil, 0, 0)
        }

        sampleCtx.interpolationQuality = .medium
        sampleCtx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let srcBytes = srcPtr.assumingMemoryBound(to: UInt8.self)
        let dstBytes = dstPtr.assumingMemoryBound(to: UInt8.self)
        let pixelCount = w * h
        var highlightClipped = 0
        var shadowCrushed = 0

        for idx in 0..<pixelCount {
            let offset = idx * 4
            let r = srcBytes[offset]
            let g = srcBytes[offset + 1]
            let b = srcBytes[offset + 2]

            if r >= 251 || g >= 251 || b >= 251 {
                // 高光溢出：预乘警示红 (R=235, G=42, B=36, A=235)
                dstBytes[offset] = 235
                dstBytes[offset + 1] = 42
                dstBytes[offset + 2] = 36
                dstBytes[offset + 3] = 235
                highlightClipped += 1
            } else if r <= 4 && g <= 4 && b <= 4 {
                // 死黑截断：预乘警示冰蓝 (R=32, G=150, B=235, A=235)
                dstBytes[offset] = 32
                dstBytes[offset + 1] = 150
                dstBytes[offset + 2] = 235
                dstBytes[offset + 3] = 235
                shadowCrushed += 1
            } else {
                dstBytes[offset] = 0
                dstBytes[offset + 1] = 0
                dstBytes[offset + 2] = 0
                dstBytes[offset + 3] = 0
            }
        }

        let total = Float(max(pixelCount, 1))
        return (
            maskCtx.makeImage(),
            Float(highlightClipped) / total,
            Float(shadowCrushed) / total
        )
    }

    private nonisolated static func decodeSmallThumbnail(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
