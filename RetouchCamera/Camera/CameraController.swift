@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Observation
import RetouchImaging
import simd
import UIKit
import Vision

/// 拍摄状态机
public enum CaptureActivityState: Equatable, Sendable {
    case idle
    case waitingForGyroStability
    case countdown(secondsRemaining: Int)
    case capturing(currentFrame: Int, totalFrames: Int, label: String)
    case liveBulb(elapsedSeconds: Double, stackedFrames: Int)
    case merging(label: String)

    public var isBusy: Bool {
        self != .idle
    }
}

/// 专业相机核心采集控制器：统一编排 AVFoundation 物理镜头控制、监看管线、5 大拍摄模式与底片落盘
@MainActor
@Observable
public final class CameraController: NSObject {
    // MARK: - 核心拍摄参数
    public var captureMode: CaptureMode = .single
    public var exposureProgram: ExposureProgram = .auto {
        didSet { applyHardwareSettings() }
    }
    public var negativeFormat: NegativeFormat = .pureBayerRAW
    public var activeLens: OpticalLens = .wide24 {
        didSet {
            if oldValue != activeLens {
                switchPhysicalLens(to: activeLens)
            }
        }
    }
    public var frameline: FramelineGuide = .none
    public var shutterTrigger: ShutterTriggerMode = .immediate

    // 手动曝光 / 光圈 ND / 白平衡 / 对焦
    public var manualISO: Float = 100 {
        didSet { applyHardwareSettings() }
    }
    public var manualShutterSeconds: Double = 1.0 / 125.0 {
        didSet { applyHardwareSettings() }
    }
    public var exposureBiasEV: Float = 0.0 {
        didSet { applyHardwareSettings() }
    }
    public var ettrHighlightProtection: Bool = true
    public var aperture: ApertureSettings = ApertureSettings()
    public var whiteBalance: WhiteBalanceSettings = WhiteBalanceSettings() {
        didSet { applyHardwareSettings() }
    }

    public var isManualFocus: Bool = false {
        didSet { applyHardwareSettings() }
    }
    public var manualLensPosition: Float = 0.55 {
        didSet {
            if isManualFocus {
                applyHardwareSettings()
            }
        }
    }
    public var isAdjustingFocusSlider: Bool = false
    public var eyeAFEnabled: Bool = true
    public var isAEAFLocked: Bool = false {
        didSet { applyHardwareSettings() }
    }

    // 多帧计算摄影配置
    public var longExposure: LongExposureSettings = LongExposureSettings()
    public var exposureBracket: ExposureBracketSettings = ExposureBracketSettings()
    public var focusBracket: FocusBracketSettings = FocusBracketSettings()
    public var pixelShift: PixelShiftSettings = PixelShiftSettings()

    // 取景器监看开关
    public var zebraEnabled: Bool = true {
        didSet { syncVideoMonitorFlags() }
    }
    public var focusPeakingEnabled: Bool = false {
        didSet { syncVideoMonitorFlags() }
    }
    public var horizonLevelEnabled: Bool = true
    public var gridOverlayEnabled: Bool = true

    // MARK: - 实时状态输出
    public private(set) var viewfinderImage: CGImage?
    public private(set) var liveHistogram: Histogram = Histogram(rgba: [0, 0, 0, 255])
    public private(set) var highlightClippedRatio: Float = 0
    public private(set) var activityState: CaptureActivityState = .idle {
        didSet { syncVideoMonitorFlags() }
    }
    public private(set) var liveISO: Float = 100
    public private(set) var liveShutterSeconds: Double = 1.0 / 125.0
    public private(set) var liveLensPosition: Float = 0.55
    public private(set) var liveKelvin: Int = 5500
    public private(set) var availableLenses: [OpticalLens] = OpticalLens.allCases
    public private(set) var supportsAppleProRAW: Bool = false
    public private(set) var isUsingSimulatedSensor: Bool = false
    public var focusPointNormalized: CGPoint = CGPoint(x: 0.5, y: 0.5)
    public var exposurePointNormalized: CGPoint = CGPoint(x: 0.5, y: 0.5)
    public private(set) var detectedEyePointNormalized: CGPoint?
    public var toastMessage: String?

    public let motion: MotionMonitor = MotionMonitor()
    public let store: NegativeStore

    private let processor: MultiFrameProcessor?
    private let session: AVCaptureSession = AVCaptureSession()
    private let sessionQueue: DispatchQueue = DispatchQueue(label: "com.moatable.RetouchCamera.session")
    private let videoQueue: DispatchQueue = DispatchQueue(label: "com.moatable.RetouchCamera.video")
    private let photoOutput: AVCapturePhotoOutput = AVCapturePhotoOutput()
    private let videoOutput: AVCaptureVideoDataOutput = AVCaptureVideoDataOutput()
    private var currentDevice: AVCaptureDevice?
    private var latestRawVideoFrame: CGImage?
    private var simulatorTimer: Timer?
    private var simPhase: Double = 0
    private var zebraPhase: Float = 0
    private var frameTickCounter: Int = 0
    private var activeCaptureTask: Task<Void, Never>?
    private var stopLiveBulbRequested: Bool = false
    private let ciContext: CIContext = CIContext()
    private let videoState: VideoPipelineState = VideoPipelineState()

    public init(store: NegativeStore) {
        self.store = store
        self.processor = try? MultiFrameProcessor()
        super.init()
    }

    // MARK: - 生命周期

    public func start() {
        motion.start()
        #if targetEnvironment(simulator)
        startSimulatorSensorLoop()
        #else
        Task {
            let granted = await requestCameraAccess()
            if granted {
                configureHardwareSession()
            } else {
                startSimulatorSensorLoop()
            }
        }
        #endif
    }

    public func stop() {
        motion.stop()
        simulatorTimer?.invalidate()
        simulatorTimer = nil
        let captureSession = session
        sessionQueue.async {
            if captureSession.isRunning {
                captureSession.stopRunning()
            }
        }
    }

    // MARK: - 交互控制（点选对焦 / 分离测光 / 灰卡白平衡 / 对焦包围 A-B 标定）

    public func setFocusPoint(_ normalized: CGPoint) {
        let clamped = CGPoint(x: min(max(normalized.x, 0.05), 0.95), y: min(max(normalized.y, 0.05), 0.95))
        focusPointNormalized = clamped
        isManualFocus = false
        guard let device = currentDevice else { return }
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = clamped
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    public func setExposurePoint(_ normalized: CGPoint) {
        let clamped = CGPoint(x: min(max(normalized.x, 0.05), 0.95), y: min(max(normalized.y, 0.05), 0.95))
        exposurePointNormalized = clamped
        guard let device = currentDevice else { return }
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = clamped
                }
                if device.isExposureModeSupported(.continuousAutoExposure) && self.exposureProgram == .auto {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    /// 灰卡点测白平衡：采样当前画面中央中性块自动反推色温与色调并锁定
    public func lockGrayCardWhiteBalance() {
        guard let frame = latestRawVideoFrame else { return }
        let sample = Self.sampleCenterPatchRGB(from: frame)
        let rRatio = sample.x / max(sample.y, 0.01)
        let bRatio = sample.z / max(sample.y, 0.01)
        // 红高蓝低说明环境偏暖（需调低 K 值或按当前中性锁死），按比值映射至 2400...9500K
        let estimatedKelvin = min(max(5500.0 * Float(bRatio / max(rRatio, 0.25)), 2400), 9500)
        let estimatedTint = min(max((sample.y - (sample.x + sample.z) * 0.5) * 180.0, -120), 120)
        whiteBalance = WhiteBalanceSettings(isManual: true, kelvin: estimatedKelvin, tint: estimatedTint)
        showToast("已按中央灰卡锁定白平衡 \(Int(estimatedKelvin))K")
    }

    /// 对焦包围：将当前镜头焦点标定为近点 A
    public func markCurrentFocusAsNearPointA() {
        let pos = isManualFocus ? manualLensPosition : liveLensPosition
        focusBracket.nearLensPosition = min(pos, focusBracket.farLensPosition)
        if pos > focusBracket.farLensPosition {
            focusBracket.nearLensPosition = pos
            focusBracket.farLensPosition = min(1.0, pos + 0.35)
        }
        showToast(String(format: "已设近点 A: %.2f", focusBracket.nearLensPosition))
    }

    /// 对焦包围：将当前镜头焦点标定为远点 B
    public func markCurrentFocusAsFarPointB() {
        let pos = isManualFocus ? manualLensPosition : liveLensPosition
        focusBracket.farLensPosition = max(pos, focusBracket.nearLensPosition)
        if pos < focusBracket.nearLensPosition {
            focusBracket.farLensPosition = pos
            focusBracket.nearLensPosition = max(0.0, pos - 0.35)
        }
        showToast(String(format: "已设远点 B: %.2f", focusBracket.farLensPosition))
    }

    public var plannedFocusBracketPositions: [Float] {
        FocusBracketingPlanner.planPositions(settings: focusBracket)
    }

    // MARK: - 快门触发与多帧执行编排

    public func triggerShutterOrStopBulb() {
        if case .liveBulb = activityState {
            stopLiveBulbRequested = true
            return
        }
        if activityState.isBusy {
            activeCaptureTask?.cancel()
            activityState = .idle
            return
        }

        activeCaptureTask = Task { [weak self] in
            guard let self else { return }
            await self.runFullCaptureSequence()
        }
    }

    private func runFullCaptureSequence() async {
        // 1. 前置防抖延时或陀螺仪稳态等待
        switch shutterTrigger {
        case .immediate:
            break
        case .gyroStable:
            if !motion.isGyroStable {
                activityState = .waitingForGyroStability
                _ = await motion.waitForStability(timeoutSeconds: 2.6)
            }
        case .timer3s:
            guard await runCountdown(seconds: 3) else { activityState = .idle; return }
        case .timer10s:
            guard await runCountdown(seconds: 10) else { activityState = .idle; return }
        }

        guard !Task.isCancelled else {
            activityState = .idle
            return
        }

        let summaryBase = makeCurrentMetadataSummary(mergedCount: 1)

        do {
            switch captureMode {
            case .single:
                try await performSingleProCapture(summaryBase: summaryBase)
            case .longExposure:
                try await performLongExposureCapture(summaryBase: summaryBase)
            case .exposureBracket:
                try await performExposureBracketCapture(summaryBase: summaryBase)
            case .focusBracket:
                try await performFocusBracketCapture(summaryBase: summaryBase)
            case .pixelShift:
                try await performPixelShiftCapture(summaryBase: summaryBase)
            }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } catch {
            showToast("拍摄失败：\(error.localizedDescription)")
        }

        activityState = .idle
    }

    private func runCountdown(seconds: Int) async -> Bool {
        for remaining in stride(from: seconds, through: 1, by: -1) {
            if Task.isCancelled { return false }
            activityState = .countdown(secondsRemaining: remaining)
            try? await Task.sleep(for: .seconds(1))
        }
        return !Task.isCancelled
    }

    // MARK: - 五大模式执行链路

    private var deviceMultiFrameMaxEdge: Int {
        ProcessInfo.processInfo.physicalMemory < 5_000_000_000 ? 2400 : 3600
    }

    private func performSingleProCapture(summaryBase: CaptureMetadataSummary) async throws {
        // 若开启了电子 ND（模拟小光圈减光），自动采样对应档位帧数做均值堆栈
        if aperture.electronicND != .off, let processor {
            let frameCount = min(aperture.electronicND.factor, 16)
            var frames: [InputSensorFrame] = []
            for i in 0..<frameCount {
                activityState = .capturing(currentFrame: i + 1, totalFrames: frameCount, label: aperture.electronicND.shortBadge)
                motion.resetBurstPeak()
                if let img = await captureSingleAlignedFrame(evOffset: 0, lensPosition: nil, jitterIndex: i) {
                    frames.append(
                        InputSensorFrame(
                            image: img,
                            gyroShiftPrior: motion.samplePixelShiftPrior(),
                            angularSpeedDPS: motion.consumeBurstPeakDPS()
                        )
                    )
                }
            }
            activityState = .merging(label: "合成 16-bit 电子 ND 底片")
            let bitmap = try processor.stackLongExposure(frames: frames, mode: .silkyWaterMean)
            var summary = summaryBase
            summary.mergedFrameCount = frames.count
            _ = try store.save16BitTIFF(
                bitmap: bitmap,
                depthBitmap: makeDepthBitmapIfRequested(width: bitmap.width, height: bitmap.height),
                summary: summary
            )
            showToast("已保存 \(aperture.electronicND.shortBadge) 16-bit TIFF 底片")
            return
        }

        activityState = .capturing(currentFrame: 1, totalFrames: 1, label: negativeFormat.badge)

        if !isUsingSimulatedSensor, negativeFormat != .linearTIFF16, let hwResult = await captureHardwareRawDNG() {
            _ = try store.saveRawDNG(
                data: hwResult.dngData,
                pixelWidth: hwResult.width,
                pixelHeight: hwResult.height,
                isProRAW: negativeFormat == .appleProRAW && supportsAppleProRAW,
                depthBitmap: hwResult.depthBitmap,
                summary: summaryBase
            )
            showToast("已保存 \(negativeFormat.badge) 数字底片")
            return
        }

        guard let processor else { return }
        let frame: CGImage?
        if !isUsingSimulatedSensor {
            frame = await captureHardwareStillCGImage(maxLongEdge: deviceMultiFrameMaxEdge)
        } else {
            frame = await captureSingleAlignedFrame(evOffset: 0, lensPosition: nil, jitterIndex: 0)
        }
        guard let frame else { return }
        let bitmap = try processor.convertSingleFrameTo16Bit(frame)
        _ = try store.save16BitTIFF(
            bitmap: bitmap,
            depthBitmap: makeDepthBitmapIfRequested(width: bitmap.width, height: bitmap.height),
            summary: summaryBase
        )
        showToast("已保存 16-bit 无损 TIFF 底片")
    }

    private func performLongExposureCapture(summaryBase: CaptureMetadataSummary) async throws {
        guard let processor else { return }
        stopLiveBulbRequested = false
        let startTime = Date()
        let targetDuration = longExposure.isLiveBulb ? 120.0 : longExposure.durationSeconds
        let maxFrames = longExposure.stackMode == .crowdRemovalMedian ? 13 : 24
        let interval = max(min(targetDuration / Double(maxFrames), 0.35), 0.08)

        var frames: [InputSensorFrame] = []
        while !Task.isCancelled {
            let elapsed = Date().timeIntervalSince(startTime)
            if longExposure.isLiveBulb {
                if stopLiveBulbRequested && !frames.isEmpty { break }
                if elapsed >= targetDuration || frames.count >= 48 { break }
                activityState = .liveBulb(elapsedSeconds: elapsed, stackedFrames: frames.count)
            } else {
                let plannedTotal = max(Int((targetDuration / interval).rounded()), 4)
                let clampedTotal = min(plannedTotal, maxFrames)
                if frames.count >= clampedTotal { break }
                activityState = .capturing(currentFrame: frames.count + 1, totalFrames: clampedTotal, label: longExposure.stackMode.title)
            }

            motion.resetBurstPeak()
            if let img = await captureSingleAlignedFrame(evOffset: 0, lensPosition: nil, jitterIndex: frames.count) {
                frames.append(
                    InputSensorFrame(
                        image: img,
                        gyroShiftPrior: motion.samplePixelShiftPrior(),
                        angularSpeedDPS: motion.consumeBurstPeakDPS()
                    )
                )
                // Live Bulb 或超过 3 帧时实时在取景器展示堆栈演进效果
                if frames.count >= 2 {
                    _ = try? processor.stackLongExposure(frames: frames, mode: longExposure.stackMode) { [weak self] liveImg, _ in
                        self?.viewfinderImage = liveImg
                    }
                }
            }
            try? await Task.sleep(for: .seconds(interval))
        }

        guard !frames.isEmpty else { return }
        var finalFrames = frames
        var rejectedCount = 0
        if (longExposure.stackMode == .silkyWaterMean || longExposure.stackMode == .crowdRemovalMedian) && frames.count >= 4 {
            let filtered = MultiFrameProcessor.filterShakyFrames(frames, maxAngularSpeedDPS: 4.5)
            if !filtered.kept.isEmpty {
                finalFrames = filtered.kept
                rejectedCount = filtered.rejectedCount
            }
        }

        activityState = .merging(label: "写出 16-bit 慢门底片")
        let actualDuration = max(Date().timeIntervalSince(startTime), longExposure.isLiveBulb ? 0.5 : longExposure.durationSeconds)
        let bitmap = try processor.stackLongExposure(frames: finalFrames, mode: longExposure.stackMode)
        var summary = summaryBase
        summary.shutterSeconds = actualDuration
        summary.mergedFrameCount = finalFrames.count
        _ = try store.save16BitTIFF(bitmap: bitmap, summary: summary)
        let rejectedNote = rejectedCount > 0 ? "（已自动剔除 \(rejectedCount) 张手抖帧）" : ""
        showToast(String(format: "长曝光完成 (%.1fs · %d帧 → 16-bit TIFF)%@", actualDuration, finalFrames.count, rejectedNote))
    }

    private func performExposureBracketCapture(summaryBase: CaptureMetadataSummary) async throws {
        guard let processor else { return }
        let offsets = exposureBracket.evOffsets(centerBias: exposureProgram.usesExposureBias ? exposureBiasEV : 0)
        var frames: [InputSensorFrame] = []
        var rawBlobs: [(data: Data, ext: String)] = []

        if !isUsingSimulatedSensor {
            frames = await captureHardwareExposureBracket(evOffsets: offsets, maxLongEdge: deviceMultiFrameMaxEdge)
            if exposureBracket.delivery == .rawSequenceFolder {
                for frame in frames {
                    if let single16 = try? processor.convertSingleFrameTo16Bit(frame.image) {
                        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tif")
                        try? TIFFCodec.write(single16, to: tempURL, compress: true)
                        if let data = try? Data(contentsOf: tempURL) {
                            rawBlobs.append((data: data, ext: "tif"))
                        }
                        try? FileManager.default.removeItem(at: tempURL)
                    }
                }
            }
        } else {
            for (index, ev) in offsets.enumerated() {
                if Task.isCancelled { return }
                activityState = .capturing(
                    currentFrame: index + 1,
                    totalFrames: offsets.count,
                    label: String(format: "AEB %+.1f EV", ev)
                )
                motion.resetBurstPeak()
                if let img = await captureSingleAlignedFrame(evOffset: ev, lensPosition: nil, jitterIndex: index) {
                    frames.append(
                        InputSensorFrame(
                            image: img,
                            evOffset: ev,
                            gyroShiftPrior: motion.samplePixelShiftPrior(),
                            angularSpeedDPS: motion.consumeBurstPeakDPS()
                        )
                    )
                    if exposureBracket.delivery == .rawSequenceFolder, let single16 = try? processor.convertSingleFrameTo16Bit(img) {
                        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tif")
                        try? TIFFCodec.write(single16, to: tempURL, compress: true)
                        if let data = try? Data(contentsOf: tempURL) {
                            rawBlobs.append((data: data, ext: "tif"))
                        }
                        try? FileManager.default.removeItem(at: tempURL)
                    }
                }
            }
        }

        guard !frames.isEmpty else { return }
        activityState = .merging(label: "合成 16-bit 线性 HDR 底片")
        let merged = try processor.mergeExposureBracket(frames: frames)
        var summary = summaryBase
        summary.mergedFrameCount = frames.count

        if exposureBracket.delivery == .rawSequenceFolder && !rawBlobs.isEmpty {
            _ = try store.saveRawSequenceFolder(frames: rawBlobs, representativeBitmap: merged, summary: summary)
            showToast("已保存 \(frames.count) 张曝光包围序列 + 16-bit HDR")
        } else {
            _ = try store.save16BitTIFF(bitmap: merged, summary: summary)
            showToast("已合成 \(frames.count) 张曝光包围 16-bit HDR 底片")
        }
    }

    private func performFocusBracketCapture(summaryBase: CaptureMetadataSummary) async throws {
        guard let processor else { return }
        let positions = FocusBracketingPlanner.planPositions(settings: focusBracket)
        var frames: [InputSensorFrame] = []
        var rawBlobs: [(data: Data, ext: String)] = []

        // 首帧前强锁 AE 与 WB，杜绝推焦途中亮度/色温漂移
        let wasLocked = isAEAFLocked
        isAEAFLocked = true
        defer { isAEAFLocked = wasLocked }

        if !isUsingSimulatedSensor, let device = currentDevice {
            await lockExposureAndWhiteBalance(device: device)
        }

        for (index, pos) in positions.enumerated() {
            if Task.isCancelled { return }
            activityState = .capturing(
                currentFrame: index + 1,
                totalFrames: positions.count,
                label: String(format: "焦点 %.2f", pos)
            )
            motion.resetBurstPeak()
            let capturedImage: CGImage?
            if !isUsingSimulatedSensor, let device = currentDevice {
                await setFocusLockedAndAwaitMotor(device: device, lensPosition: pos)
                capturedImage = await captureHardwareStillCGImage(maxLongEdge: deviceMultiFrameMaxEdge)
            } else {
                capturedImage = await captureSingleAlignedFrame(evOffset: 0, lensPosition: pos, jitterIndex: index)
            }

            if let img = capturedImage {
                frames.append(
                    InputSensorFrame(
                        image: img,
                        lensPosition: pos,
                        gyroShiftPrior: motion.samplePixelShiftPrior(),
                        angularSpeedDPS: motion.consumeBurstPeakDPS()
                    )
                )
                if focusBracket.delivery == .rawSequenceFolder, let single16 = try? processor.convertSingleFrameTo16Bit(img) {
                    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tif")
                    try? TIFFCodec.write(single16, to: tempURL, compress: true)
                    if let data = try? Data(contentsOf: tempURL) {
                        rawBlobs.append((data: data, ext: "tif"))
                    }
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }
        }

        guard !frames.isEmpty else { return }
        activityState = .merging(label: "呼吸效应对齐 + 景深合成")
        let merged = try processor.mergeFocusStack(
            frames: frames,
            compensateBreathing: focusBracket.compensateBreathing
        )
        var summary = summaryBase
        summary.mergedFrameCount = frames.count

        if focusBracket.delivery == .rawSequenceFolder && !rawBlobs.isEmpty {
            _ = try store.saveRawSequenceFolder(frames: rawBlobs, representativeBitmap: merged, summary: summary)
            showToast("已保存 \(frames.count) 张对焦包围序列 + 合成图")
        } else {
            _ = try store.save16BitTIFF(bitmap: merged, summary: summary)
            showToast("对焦包围完成 (\(frames.count)层 → 16-bit 全景深底片)")
        }
    }

    private func performPixelShiftCapture(summaryBase: CaptureMetadataSummary) async throws {
        guard let processor else { return }
        let total = pixelShift.frameCount
        var frames: [InputSensorFrame] = []

        for index in 0..<total {
            if Task.isCancelled { return }
            activityState = .capturing(
                currentFrame: index + 1,
                totalFrames: total,
                label: pixelShift.outputScale.title
            )
            motion.resetBurstPeak()
            let capturedImage: CGImage?
            if !isUsingSimulatedSensor {
                capturedImage = await captureHardwareStillCGImage(maxLongEdge: deviceMultiFrameMaxEdge)
            } else {
                capturedImage = await captureSingleAlignedFrame(evOffset: 0, lensPosition: nil, jitterIndex: index)
            }
            if let img = capturedImage {
                frames.append(
                    InputSensorFrame(
                        image: img,
                        gyroShiftPrior: motion.samplePixelShiftPrior(),
                        angularSpeedDPS: motion.consumeBurstPeakDPS()
                    )
                )
            }
            if isUsingSimulatedSensor {
                try? await Task.sleep(for: .milliseconds(35))
            }
        }

        guard !frames.isEmpty else { return }
        let filtered = MultiFrameProcessor.filterShakyFrames(frames)
        let cleanFrames = filtered.kept.isEmpty ? frames : filtered.kept
        let rejectedCount = filtered.kept.isEmpty ? 0 : filtered.rejectedCount

        activityState = .merging(label: "亚像素对齐超分 + 鬼影剔除")
        let superResBitmap = try processor.mergePixelShift(frames: cleanFrames, settings: pixelShift)
        var summary = summaryBase
        summary.mergedFrameCount = cleanFrames.count
        _ = try store.save16BitTIFF(bitmap: superResBitmap, summary: summary)
        let rejectedNote = rejectedCount > 0 ? "（已自动剔除 \(rejectedCount) 张手抖帧）" : ""
        showToast("像素位移完成 (\(superResBitmap.width)×\(superResBitmap.height) 16-bit TIFF)\(rejectedNote)")
    }

    // MARK: - 单帧采集底层（兼容真机 AVFoundation 与模拟器高保真仿真源）

    private func captureSingleAlignedFrame(evOffset: Float, lensPosition: Float?, jitterIndex: Int) async -> CGImage? {
        if isUsingSimulatedSensor {
            let angle = Double(jitterIndex) * 2.39996
            let radius: Float = jitterIndex == 0 ? 0 : 0.42
            let jitter = SIMD2<Float>(Float(cos(angle)) * radius, Float(sin(angle)) * radius)
            simPhase += 0.08
            return SimulatorSensorScene.render(
                SimulatorSensorScene.RenderRequest(
                    width: 960,
                    height: 1280,
                    lens: activeLens,
                    iso: exposureProgram.controlsISO ? manualISO : liveISO,
                    shutterSeconds: exposureProgram.controlsShutter ? manualShutterSeconds : liveShutterSeconds,
                    evBias: evOffset,
                    ndStops: aperture.electronicND.stops,
                    kelvin: whiteBalance.isManual ? whiteBalance.kelvin : 5500,
                    tint: whiteBalance.isManual ? whiteBalance.tint : 0,
                    lensPosition: lensPosition ?? (isManualFocus ? manualLensPosition : liveLensPosition),
                    timePhase: simPhase,
                    subpixelJitter: jitter
                )
            )
        }

        if let device = currentDevice {
            await applyTemporaryBracketOverrides(device: device, evOffset: evOffset, lensPosition: lensPosition)
            try? await Task.sleep(for: .milliseconds(lensPosition != nil ? 65 : 35))
        }
        return latestRawVideoFrame
    }

    private func applyTemporaryBracketOverrides(device: AVCaptureDevice, evOffset: Float, lensPosition: Float?) async {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                do {
                    try device.lockForConfiguration()
                    if let lensPosition, device.isLockingFocusWithCustomLensPositionSupported {
                        device.setFocusModeLocked(lensPosition: min(max(lensPosition, 0), 1)) { _ in }
                    }
                    if abs(evOffset) > 0.01 {
                        let clamped = min(max(evOffset, device.minExposureTargetBias), device.maxExposureTargetBias)
                        device.setExposureTargetBias(clamped) { _ in }
                    }
                    device.unlockForConfiguration()
                } catch {}
                continuation.resume()
            }
        }
    }

    private func lockExposureAndWhiteBalance(device: AVCaptureDevice) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                do {
                    try device.lockForConfiguration()
                    if device.isExposureModeSupported(.locked) {
                        device.exposureMode = .locked
                    }
                    if device.isWhiteBalanceModeSupported(.locked) {
                        device.whiteBalanceMode = .locked
                    }
                    device.unlockForConfiguration()
                } catch {}
                continuation.resume()
            }
        }
    }

    /// 驱动真机音圈马达（VCM）到位并等待 35ms 机械微震衰减（内置 450ms 超时兜底防止永不回调）
    private func setFocusLockedAndAwaitMotor(device: AVCaptureDevice, lensPosition: Float) async {
        let clampedPos = min(max(lensPosition, 0.0), 1.0)
        let captureSession = session
        let queue = sessionQueue
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = ContinuationGate(continuation: continuation)
            queue.async {
                guard captureSession.isRunning, device.isLockingFocusWithCustomLensPositionSupported else {
                    gate.resumeOnce()
                    return
                }
                do {
                    try device.lockForConfiguration()
                    device.setFocusModeLocked(lensPosition: clampedPos) { _ in
                        gate.resumeOnce()
                    }
                    device.unlockForConfiguration()
                } catch {
                    gate.resumeOnce()
                    return
                }
                queue.asyncAfter(deadline: .now() + .milliseconds(450)) {
                    gate.resumeOnce()
                }
            }
        }
        try? await Task.sleep(for: .milliseconds(35))
    }

    fileprivate struct HardwareRawCaptureResult: @unchecked Sendable {
        internal let dngData: Data
        internal let width: Int
        internal let height: Int
        internal let depthBitmap: TIFFCodec.Bitmap?

        internal init(dngData: Data, width: Int, height: Int, depthBitmap: TIFFCodec.Bitmap?) {
            self.dngData = dngData
            self.width = width
            self.height = height
            self.depthBitmap = depthBitmap
        }
    }

    private struct DeviceExposureSnapshot: Sendable {
        internal let minDuration: CMTime
        internal let maxDuration: CMTime
        internal let minISO: Float
        internal let maxISO: Float
        internal let currentDurationSeconds: Double
        internal let currentISO: Float
        internal let minBias: Float
        internal let maxBias: Float

        internal init(
            minDuration: CMTime,
            maxDuration: CMTime,
            minISO: Float,
            maxISO: Float,
            currentDurationSeconds: Double,
            currentISO: Float,
            minBias: Float,
            maxBias: Float
        ) {
            self.minDuration = minDuration
            self.maxDuration = maxDuration
            self.minISO = minISO
            self.maxISO = maxISO
            self.currentDurationSeconds = currentDurationSeconds
            self.currentISO = currentISO
            self.minBias = minBias
            self.maxBias = maxBias
        }
    }

    private func captureHardwareRawDNG() async -> HardwareRawCaptureResult? {
        guard currentDevice != nil else { return nil }
        let wantProRAW = negativeFormat == .appleProRAW && supportsAppleProRAW
        let availableRawFormats = photoOutput.availableRawPhotoPixelFormatTypes
        let chosenRawFormat = availableRawFormats.first { fmt in
            wantProRAW ? AVCapturePhotoOutput.isAppleProRAWPixelFormat(fmt) : AVCapturePhotoOutput.isBayerRAWPixelFormat(fmt)
        } ?? availableRawFormats.first

        guard let rawFormat = chosenRawFormat else { return nil }
        let isProRAW = AVCapturePhotoOutput.isAppleProRAWPixelFormat(rawFormat)
        let settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
        // Pure Bayer RAW 仅允许 .speed，传入 .balanced/.quality 会直接抛出 NSInvalidArgumentException
        settings.photoQualityPrioritization = isProRAW ? photoOutput.maxPhotoQualityPrioritization : .speed
        // 深度附属数据仅在 Apple ProRAW 且 output 已开启深度交付时启用，避免 Pure Bayer RAW 被系统拒绝
        if photoOutput.isDepthDataDeliveryEnabled && isProRAW && aperture.captureDepthSidecar {
            settings.isDepthDataDeliveryEnabled = true
        }

        let captureSession = session
        return await withCheckedContinuation { continuation in
            let delegate = SingleRawPhotoCaptureDelegate { result in
                continuation.resume(returning: result)
            }
            delegate.retainUntilFinished()
            sessionQueue.async { [photoOutput] in
                guard captureSession.isRunning else {
                    delegate.failImmediately()
                    return
                }
                photoOutput.capturePhoto(with: settings, delegate: delegate)
            }
        }
    }

    /// 触发真机 OIS 光学防抖全分辨率静态拍照，并按 EXIF 方向矫正且限制长边防 OOM
    private func captureHardwareStillCGImage(maxLongEdge: Int) async -> CGImage? {
        guard !isUsingSimulatedSensor, currentDevice != nil else { return nil }
        let settings = AVCapturePhotoSettings()
        settings.photoQualityPrioritization = Self.safeProcessedQualityPrioritization(
            desired: .balanced,
            maxSupported: photoOutput.maxPhotoQualityPrioritization
        )
        settings.isDepthDataDeliveryEnabled = false

        let captureSession = session
        return await withCheckedContinuation { continuation in
            let delegate = SingleProcessedPhotoCaptureDelegate(maxLongEdge: maxLongEdge) { image in
                continuation.resume(returning: image)
            }
            delegate.retainUntilFinished()
            sessionQueue.async { [photoOutput] in
                guard captureSession.isRunning else {
                    delegate.failImmediately()
                    return
                }
                photoOutput.capturePhoto(with: settings, delegate: delegate)
            }
        }
    }

    /// 真机硬件曝光包围连拍（基于 AVCapturePhotoBracketSettings，按 maxBracketedCapturePhotoCount 分批防崩溃 + 手持安全快门保护）
    private func captureHardwareExposureBracket(evOffsets: [Float], maxLongEdge: Int) async -> [InputSensorFrame] {
        guard !isUsingSimulatedSensor, let device = currentDevice, !evOffsets.isEmpty else { return [] }

        let maxBatch = photoOutput.maxBracketedCapturePhotoCount
        if maxBatch <= 0 {
            var fallbackFrames: [InputSensorFrame] = []
            for (index, ev) in evOffsets.enumerated() {
                if Task.isCancelled { break }
                activityState = .capturing(
                    currentFrame: index + 1,
                    totalFrames: evOffsets.count,
                    label: String(format: "AEB %+.1f EV", ev)
                )
                motion.resetBurstPeak()
                await applyTemporaryBracketOverrides(device: device, evOffset: ev, lensPosition: nil)
                try? await Task.sleep(for: .milliseconds(45))
                if let img = await captureHardwareStillCGImage(maxLongEdge: maxLongEdge) {
                    fallbackFrames.append(
                        InputSensorFrame(
                            image: img,
                            evOffset: ev,
                            gyroShiftPrior: motion.samplePixelShiftPrior(),
                            angularSpeedDPS: motion.consumeBurstPeakDPS()
                        )
                    )
                }
            }
            return fallbackFrames
        }

        let snapshot = await readDeviceExposureSnapshot(device: device)
        let minDur = max(snapshot.minDuration.seconds, 1.0 / 100_000.0)
        let maxDur = max(minDur, snapshot.maxDuration.seconds)
        let rawBaseDur = exposureProgram.controlsShutter ? manualShutterSeconds : snapshot.currentDurationSeconds
        let rawBaseISO = exposureProgram.controlsISO ? manualISO : snapshot.currentISO
        let baseDuration = min(max((rawBaseDur.isFinite && rawBaseDur > 0) ? rawBaseDur : (1.0 / 125.0), minDur), maxDur)
        let baseISO = min(max((rawBaseISO.isFinite && rawBaseISO > 0) ? rawBaseISO : snapshot.minISO, snapshot.minISO), snapshot.maxISO)
        let safeMaxDuration = min(max(MotionMonitor.safeHandheldShutterSeconds(for: activeLens), minDur), maxDur)
        let tripodMounted = motion.isTripodMounted
        let useAutoBiasOnTripod = exposureProgram.usesExposureBias

        let batchSize = max(1, maxBatch)
        let codec: AVVideoCodecType = photoOutput.availablePhotoCodecTypes.contains(.jpeg)
            ? .jpeg
            : (photoOutput.availablePhotoCodecTypes.first ?? .jpeg)
        let processedFormat: [String: Any] = [AVVideoCodecKey: codec]
        let captureSession = session

        var collectedFrames: [InputSensorFrame] = []
        var batchStart = 0

        while batchStart < evOffsets.count {
            if Task.isCancelled { break }
            let batchEnd = min(batchStart + batchSize, evOffsets.count)
            let batchOffsets = Array(evOffsets[batchStart..<batchEnd])

            let label: String
            if batchOffsets.count == 1, let onlyEV = batchOffsets.first {
                label = String(format: "AEB %+.1f EV", onlyEV)
            } else if let firstEV = batchOffsets.first, let lastEV = batchOffsets.last {
                label = String(format: "AEB %+.1f…%+.1f EV", firstEV, lastEV)
            } else {
                label = "AEB"
            }
            activityState = .capturing(
                currentFrame: batchStart + 1,
                totalFrames: evOffsets.count,
                label: label
            )

            let bracketedSettings: [AVCaptureBracketedStillImageSettings] = batchOffsets.map { ev in
                if !tripodMounted {
                    let computed = Self.computeHandheldBracketExposure(
                        evOffset: ev,
                        baseDuration: baseDuration,
                        baseISO: baseISO,
                        safeMaxDuration: safeMaxDuration,
                        minTime: snapshot.minDuration,
                        maxTime: snapshot.maxDuration,
                        minISO: snapshot.minISO,
                        maxISO: snapshot.maxISO
                    )
                    return AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                        exposureDuration: computed.duration,
                        iso: computed.iso
                    )
                } else if useAutoBiasOnTripod {
                    let clampedBias = min(max(ev, snapshot.minBias), snapshot.maxBias)
                    return AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(
                        exposureTargetBias: clampedBias
                    )
                } else {
                    let computed = Self.computeTripodBracketExposure(
                        evOffset: ev,
                        baseDuration: baseDuration,
                        baseISO: baseISO,
                        minTime: snapshot.minDuration,
                        maxTime: snapshot.maxDuration,
                        minISO: snapshot.minISO,
                        maxISO: snapshot.maxISO
                    )
                    return AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                        exposureDuration: computed.duration,
                        iso: computed.iso
                    )
                }
            }

            let bracketSettings = AVCapturePhotoBracketSettings(
                rawPixelFormatType: 0,
                processedFormat: processedFormat,
                bracketedSettings: bracketedSettings
            )
            bracketSettings.photoQualityPrioritization = .speed
            if photoOutput.isLensStabilizationDuringBracketedCaptureSupported {
                bracketSettings.isLensStabilizationEnabled = true
            }

            motion.resetBurstPeak()
            let batchImages: [(evOffset: Float, image: CGImage)] = await withCheckedContinuation { continuation in
                let delegate = BracketPhotoCaptureDelegate(evOffsets: batchOffsets, maxLongEdge: maxLongEdge) { results in
                    continuation.resume(returning: results)
                }
                delegate.retainUntilFinished()
                sessionQueue.async { [photoOutput] in
                    guard captureSession.isRunning else {
                        delegate.failImmediately()
                        return
                    }
                    photoOutput.capturePhoto(with: bracketSettings, delegate: delegate)
                }
            }

            let batchPeakDPS = motion.consumeBurstPeakDPS()
            let shiftPrior = motion.samplePixelShiftPrior()
            for item in batchImages {
                collectedFrames.append(
                    InputSensorFrame(
                        image: item.image,
                        evOffset: item.evOffset,
                        gyroShiftPrior: shiftPrior,
                        angularSpeedDPS: batchPeakDPS
                    )
                )
            }

            batchStart = batchEnd
        }

        return collectedFrames
    }

    private func readDeviceExposureSnapshot(device: AVCaptureDevice) async -> DeviceExposureSnapshot {
        await withCheckedContinuation { (continuation: CheckedContinuation<DeviceExposureSnapshot, Never>) in
            sessionQueue.async {
                let fmt = device.activeFormat
                let snap = DeviceExposureSnapshot(
                    minDuration: fmt.minExposureDuration,
                    maxDuration: fmt.maxExposureDuration,
                    minISO: fmt.minISO,
                    maxISO: fmt.maxISO,
                    currentDurationSeconds: device.exposureDuration.seconds,
                    currentISO: device.iso,
                    minBias: device.minExposureTargetBias,
                    maxBias: device.maxExposureTargetBias
                )
                continuation.resume(returning: snap)
            }
        }
    }

    /// 手持曝光包围参数计算：+EV 优先提升 ISO 至 maxISO 再放慢快门（严格保护安全快门）；-EV 优先缩短快门保持低 ISO 纯净度
    private static func computeHandheldBracketExposure(
        evOffset: Float,
        baseDuration: Double,
        baseISO: Float,
        safeMaxDuration: Double,
        minTime: CMTime,
        maxTime: CMTime,
        minISO: Float,
        maxISO: Float
    ) -> (duration: CMTime, iso: Float) {
        let minDur = max(minTime.seconds, 1.0 / 100_000.0)
        let maxDur = max(minDur, maxTime.seconds)
        let evMultiplier = pow(2.0, Double(evOffset))
        let exposureProduct = baseDuration * Double(baseISO) * evMultiplier

        let finalDuration: Double
        let finalISO: Float

        if evOffset >= 0 {
            let cappedDuration = min(max(min(baseDuration, safeMaxDuration), minDur), maxDur)
            let isoNeeded = exposureProduct / cappedDuration
            if isoNeeded <= Double(maxISO) {
                finalDuration = cappedDuration
                finalISO = min(max(Float(isoNeeded), minISO), maxISO)
            } else {
                finalISO = maxISO
                finalDuration = min(max(exposureProduct / Double(maxISO), minDur), maxDur)
            }
        } else {
            let shortenedDuration = baseDuration * evMultiplier
            if shortenedDuration <= safeMaxDuration {
                if shortenedDuration >= minDur {
                    finalDuration = min(max(shortenedDuration, minDur), maxDur)
                    finalISO = min(max(baseISO, minISO), maxISO)
                } else {
                    finalDuration = minDur
                    finalISO = min(max(Float(exposureProduct / minDur), minISO), maxISO)
                }
            } else {
                let cappedDuration = min(max(safeMaxDuration, minDur), maxDur)
                let isoNeeded = exposureProduct / cappedDuration
                if isoNeeded <= Double(maxISO) {
                    finalDuration = cappedDuration
                    finalISO = min(max(Float(isoNeeded), minISO), maxISO)
                } else {
                    finalISO = maxISO
                    finalDuration = min(max(exposureProduct / Double(maxISO), minDur), maxDur)
                }
            }
        }

        let clampedTime = clampedExposureCMTime(seconds: finalDuration, minTime: minTime, maxTime: maxTime)
        let clampedISO = min(max(finalISO, minISO), maxISO)
        return (duration: clampedTime, iso: clampedISO)
    }

    /// 三脚架手动包围计算：固定低 ISO 优先调节快门时长换取最大动态范围
    private static func computeTripodBracketExposure(
        evOffset: Float,
        baseDuration: Double,
        baseISO: Float,
        minTime: CMTime,
        maxTime: CMTime,
        minISO: Float,
        maxISO: Float
    ) -> (duration: CMTime, iso: Float) {
        let minDur = max(minTime.seconds, 1.0 / 100_000.0)
        let maxDur = max(minDur, maxTime.seconds)
        let evMultiplier = pow(2.0, Double(evOffset))
        let targetDuration = baseDuration * evMultiplier
        let finalDuration: Double
        let finalISO: Float

        if targetDuration >= minDur && targetDuration <= maxDur {
            finalDuration = targetDuration
            finalISO = baseISO
        } else {
            finalDuration = min(max(targetDuration, minDur), maxDur)
            let remainingFactor = targetDuration / max(finalDuration, minDur)
            finalISO = min(max(Float(Double(baseISO) * remainingFactor), minISO), maxISO)
        }

        let clampedTime = clampedExposureCMTime(seconds: finalDuration, minTime: minTime, maxTime: maxTime)
        return (duration: clampedTime, iso: min(max(finalISO, minISO), maxISO))
    }

    private static func clampedExposureCMTime(seconds: Double, minTime: CMTime, maxTime: CMTime) -> CMTime {
        let safeSeconds = seconds.isFinite && seconds > 0 ? seconds : minTime.seconds
        let candidate = CMTimeMakeWithSeconds(safeSeconds, preferredTimescale: 1_000_000_000)
        if CMTimeCompare(candidate, minTime) < 0 { return minTime }
        if CMTimeCompare(candidate, maxTime) > 0 { return maxTime }
        return candidate
    }

    private static func safeProcessedQualityPrioritization(
        desired: AVCapturePhotoOutput.QualityPrioritization,
        maxSupported: AVCapturePhotoOutput.QualityPrioritization
    ) -> AVCapturePhotoOutput.QualityPrioritization {
        desired.rawValue <= maxSupported.rawValue ? desired : maxSupported
    }

    nonisolated fileprivate static func decodeUprightCGImage(from data: Data, maxLongEdge: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxLongEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: - 真机 AVCaptureSession 配置与物理镜头硬锁定

    private func requestCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        default:
            return false
        }
    }

    private func configureHardwareSession() {
        let discovered = discoverPhysicalLenses()
        if discovered.isEmpty {
            startSimulatorSensorLoop()
            return
        }
        availableLenses = discovered.keys.sorted { $0.focalLengthMM < $1.focalLengthMM }
        if !availableLenses.contains(activeLens), let fallback = availableLenses.first {
            activeLens = fallback
        }

        guard let targetDevice = resolveDevice(for: activeLens) else {
            startSimulatorSensorLoop()
            return
        }

        isUsingSimulatedSensor = false
        currentDevice = targetDevice
        let captureSession = session
        let pOut = photoOutput
        let vOut = videoOutput
        let vQueue = videoQueue

        sessionQueue.async { [weak self] in
            guard let self else { return }
            captureSession.beginConfiguration()
            captureSession.sessionPreset = .photo

            for input in captureSession.inputs {
                captureSession.removeInput(input)
            }
            if let input = try? AVCaptureDeviceInput(device: targetDevice), captureSession.canAddInput(input) {
                captureSession.addInput(input)
            }

            if !captureSession.outputs.contains(pOut), captureSession.canAddOutput(pOut) {
                captureSession.addOutput(pOut)
            }
            if pOut.isAppleProRAWSupported {
                pOut.isAppleProRAWEnabled = true
            }
            pOut.maxPhotoQualityPrioritization = .quality
            if pOut.isZeroShutterLagSupported {
                pOut.isZeroShutterLagEnabled = true
            }
            if pOut.isDepthDataDeliverySupported {
                pOut.isDepthDataDeliveryEnabled = true
            }
            if let photoConn = pOut.connection(with: .video), photoConn.isVideoRotationAngleSupported(90) {
                photoConn.videoRotationAngle = 90
            }

            vOut.alwaysDiscardsLateVideoFrames = true
            vOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            vOut.setSampleBufferDelegate(self, queue: vQueue)
            if !captureSession.outputs.contains(vOut), captureSession.canAddOutput(vOut) {
                captureSession.addOutput(vOut)
            }
            if let conn = vOut.connection(with: .video), conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }

            // iPhone 16 / 17 相机控制实体按键集成（iOS 18+）
            if #available(iOS 18.0, *) {
                if captureSession.supportsControls {
                    for ctrl in captureSession.controls {
                        captureSession.removeControl(ctrl)
                    }
                    let evSlider = AVCaptureSystemExposureBiasSlider(device: targetDevice) { [weak self] bias in
                        Task { @MainActor in
                            self?.exposureBiasEV = bias
                        }
                    }
                    if captureSession.canAddControl(evSlider) {
                        captureSession.addControl(evSlider)
                    }
                }
            }

            captureSession.commitConfiguration()
            captureSession.startRunning()

            let proRawSupported = pOut.isAppleProRAWSupported
            Task { @MainActor [weak self] in
                self?.supportsAppleProRAW = proRawSupported
                self?.applyHardwareSettings()
            }
        }
    }

    private func discoverPhysicalLenses() -> [OpticalLens: AVCaptureDevice] {
        var map: [OpticalLens: AVCaptureDevice] = [:]
        if let uw = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) {
            map[.ultraWide13] = uw
        }
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) {
            map[.wide24] = wide
            map[.sensorCrop48] = wide
        }
        if let tele = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back) {
            map[.tele120] = tele
        }
        return map
    }

    private func resolveDevice(for lens: OpticalLens) -> AVCaptureDevice? {
        let map = discoverPhysicalLenses()
        return map[lens] ?? map[.wide24] ?? map.values.first
    }

    private func switchPhysicalLens(to lens: OpticalLens) {
        if isUsingSimulatedSensor { return }
        guard let target = resolveDevice(for: lens) else { return }
        let zoomFactor: CGFloat = (lens == .sensorCrop48) ? min(2.0, target.maxAvailableVideoZoomFactor) : 1.0
        currentDevice = target
        let captureSession = session
        let pOut = photoOutput
        let vOut = videoOutput

        sessionQueue.async { [weak self] in
            captureSession.beginConfiguration()
            for input in captureSession.inputs {
                captureSession.removeInput(input)
            }
            if let newInput = try? AVCaptureDeviceInput(device: target), captureSession.canAddInput(newInput) {
                captureSession.addInput(newInput)
            }
            if let conn = vOut.connection(with: .video), conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }
            if let photoConn = pOut.connection(with: .video), photoConn.isVideoRotationAngleSupported(90) {
                photoConn.videoRotationAngle = 90
            }
            captureSession.commitConfiguration()
            do {
                try target.lockForConfiguration()
                target.videoZoomFactor = zoomFactor
                target.unlockForConfiguration()
            } catch {}
            Task { @MainActor [weak self] in
                self?.applyHardwareSettings()
            }
        }
    }

    private func applyHardwareSettings() {
        if isUsingSimulatedSensor {
            liveISO = exposureProgram.controlsISO ? manualISO : 100
            liveShutterSeconds = exposureProgram.controlsShutter ? manualShutterSeconds : (1.0 / 125.0)
            liveLensPosition = isManualFocus ? manualLensPosition : 0.55
            liveKelvin = whiteBalance.isManual ? Int(whiteBalance.kelvin) : 5500
            return
        }

        guard let device = currentDevice else { return }
        let prog = exposureProgram
        let targetISO = manualISO
        let targetShutter = manualShutterSeconds
        let bias = exposureBiasEV
        let manualFoc = isManualFocus
        let lensPos = manualLensPosition
        let wb = whiteBalance
        let locked = isAEAFLocked

        sessionQueue.async {
            do {
                try device.lockForConfiguration()

                if locked {
                    if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                    if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
                    if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
                    device.unlockForConfiguration()
                    return
                }

                // 1. 曝光档位控制
                let minISO = device.activeFormat.minISO
                let maxISO = device.activeFormat.maxISO
                let minDur = device.activeFormat.minExposureDuration.seconds
                let maxDur = min(device.activeFormat.maxExposureDuration.seconds, 1.0)

                switch prog {
                case .auto:
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                    let clampedBias = min(max(bias, device.minExposureTargetBias), device.maxExposureTargetBias)
                    device.setExposureTargetBias(clampedBias, completionHandler: nil)

                case .manual:
                    if device.isExposureModeSupported(.custom) {
                        let iso = min(max(targetISO, minISO), maxISO)
                        let sec = min(max(targetShutter, minDur), maxDur)
                        let cmDur = CMTimeMakeWithSeconds(sec, preferredTimescale: 1_000_000)
                        device.setExposureModeCustom(duration: cmDur, iso: iso, completionHandler: nil)
                    }

                case .isoPriority:
                    if device.isExposureModeSupported(.custom) {
                        let iso = min(max(targetISO, minISO), maxISO)
                        let currentSec = max(device.exposureDuration.seconds, 1.0 / 250.0)
                        let offsetStops = Double(device.exposureTargetOffset + bias)
                        let adjustedSec = min(max(currentSec * pow(2.0, -offsetStops * 0.5), minDur), maxDur)
                        device.setExposureModeCustom(
                            duration: CMTimeMakeWithSeconds(adjustedSec, preferredTimescale: 1_000_000),
                            iso: iso,
                            completionHandler: nil
                        )
                    }

                case .shutterPriority:
                    if device.isExposureModeSupported(.custom) {
                        let sec = min(max(targetShutter, minDur), maxDur)
                        let currentISO = max(device.iso, minISO)
                        let offsetStops = Float(device.exposureTargetOffset) + bias
                        let adjustedISO = min(max(currentISO * pow(2.0, -offsetStops * 0.5), minISO), maxISO)
                        device.setExposureModeCustom(
                            duration: CMTimeMakeWithSeconds(sec, preferredTimescale: 1_000_000),
                            iso: adjustedISO,
                            completionHandler: nil
                        )
                    }
                }

                // 2. 对焦控制
                if manualFoc, device.isLockingFocusWithCustomLensPositionSupported {
                    device.setFocusModeLocked(lensPosition: min(max(lensPos, 0), 1), completionHandler: nil)
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }

                // 3. 白平衡控制（必须钳制至 [1.0, maxWhiteBalanceGain]，否则真机抛异常）
                if wb.isManual, device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                    let tempTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                        temperature: wb.kelvin,
                        tint: wb.tint
                    )
                    var gains = device.deviceWhiteBalanceGains(for: tempTint)
                    let maxGain = device.maxWhiteBalanceGain
                    gains.redGain = min(max(gains.redGain, 1.0), maxGain)
                    gains.greenGain = min(max(gains.greenGain, 1.0), maxGain)
                    gains.blueGain = min(max(gains.blueGain, 1.0), maxGain)
                    device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }

                device.unlockForConfiguration()
            } catch {}
        }
    }

    // MARK: - 模拟器实时传感器循环

    private func startSimulatorSensorLoop() {
        isUsingSimulatedSensor = true
        supportsAppleProRAW = false
        liveISO = manualISO
        liveShutterSeconds = manualShutterSeconds
        liveLensPosition = manualLensPosition
        liveKelvin = Int(whiteBalance.kelvin)

        simulatorTimer?.invalidate()
        simulatorTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepSimulatorFrame()
            }
        }
        stepSimulatorFrame()
    }

    private func stepSimulatorFrame() {
        if case .liveBulb = activityState { return }
        simPhase += 0.025
        zebraPhase = (zebraPhase + 0.8).truncatingRemainder(dividingBy: 12.0)
        frameTickCounter += 1

        guard let rawImage = SimulatorSensorScene.render(
            SimulatorSensorScene.RenderRequest(
                width: 600,
                height: 800,
                lens: activeLens,
                iso: exposureProgram.controlsISO ? manualISO : 100,
                shutterSeconds: exposureProgram.controlsShutter ? manualShutterSeconds : (1.0 / 125.0),
                evBias: exposureProgram.usesExposureBias ? exposureBiasEV : 0,
                ndStops: aperture.electronicND.stops,
                kelvin: whiteBalance.isManual ? whiteBalance.kelvin : 5500,
                tint: whiteBalance.isManual ? whiteBalance.tint : 0,
                lensPosition: isManualFocus ? manualLensPosition : 0.52,
                timePhase: simPhase
            )
        ) else { return }

        latestRawVideoFrame = rawImage
        if let processor {
            let computeHist = (frameTickCounter % 4 == 1)
            let res = processor.analyzeViewfinder(
                frame: rawImage,
                zebraEnabled: zebraEnabled,
                zebraPhase: zebraPhase,
                peakingEnabled: focusPeakingEnabled,
                computeHistogram: computeHist
            )
            viewfinderImage = res.displayImage
            if computeHist {
                liveHistogram = res.histogram
                highlightClippedRatio = res.highlightClippedRatio
            }
        } else {
            viewfinderImage = rawImage
        }
    }

    // MARK: - 辅助计算

    private func makeCurrentMetadataSummary(mergedCount: Int) -> CaptureMetadataSummary {
        CaptureMetadataSummary(
            mode: captureMode,
            lensMM: activeLens.focalLengthMM,
            fNumber: activeLens.nominalFNumber,
            virtualFStop: aperture.captureDepthSidecar ? aperture.targetVirtualFStop : nil,
            electronicNDStops: aperture.electronicND.stops,
            shutterSeconds: exposureProgram.controlsShutter ? manualShutterSeconds : liveShutterSeconds,
            iso: exposureProgram.controlsISO ? manualISO : liveISO,
            kelvin: whiteBalance.isManual ? Int(whiteBalance.kelvin) : liveKelvin,
            tint: whiteBalance.isManual ? Int(whiteBalance.tint) : 0,
            mergedFrameCount: mergedCount,
            frameline: frameline,
            pitchDegrees: motion.pitchDegrees,
            rollDegrees: motion.rollDegrees
        )
    }

    private func makeDepthBitmapIfRequested(width: Int, height: Int) -> TIFFCodec.Bitmap? {
        guard aperture.captureDepthSidecar else { return nil }
        let dw = max(width / 4, 160)
        let dh = max(height / 4, 120)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let bmp = TIFFCodec.Bitmap(width: dw, height: dh, bitsPerComponent: 16, hasAlpha: false, space: space) else {
            return nil
        }
        let ptr = bmp.data.mutableBytes.assumingMemoryBound(to: UInt16.self)
        for y in 0..<dh {
            let depthVal = UInt16(clamping: Int((Float(dh - y) / Float(max(dh, 1))) * 65535.0)).littleEndian
            for x in 0..<dw {
                let offset = (y * dw + x) * 4
                ptr[offset] = depthVal
                ptr[offset + 1] = depthVal
                ptr[offset + 2] = depthVal
                ptr[offset + 3] = 0xFFFF
            }
        }
        return bmp
    }

    private func syncVideoMonitorFlags() {
        let bulb: Bool
        if case .liveBulb = activityState { bulb = true } else { bulb = false }
        videoState.update(zebra: zebraEnabled, peaking: focusPeakingEnabled, isLiveBulb: bulb)
    }

    private func showToast(_ text: String) {
        toastMessage = text
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            if self?.toastMessage == text {
                self?.toastMessage = nil
            }
        }
    }

    private static func sampleCenterPatchRGB(from image: CGImage) -> SIMD3<Float> {
        let size = 24
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let cropRect = CGRect(
            x: max(0, image.width / 2 - size / 2),
            y: max(0, image.height / 2 - size / 2),
            width: min(size, image.width),
            height: min(size, image.height)
        )
        if let cropped = image.cropping(to: cropRect),
           let ctx = CGContext(
               data: &rgba,
               width: size,
               height: size,
               bitsPerComponent: 8,
               bytesPerRow: size * 4,
               space: space,
               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ) {
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: size, height: size))
        }
        var rSum: Float = 0, gSum: Float = 0, bSum: Float = 0
        let total = Float(size * size)
        for i in stride(from: 0, to: rgba.count - 3, by: 4) {
            rSum += Float(rgba[i]) / 255.0
            gSum += Float(rgba[i + 1]) / 255.0
            bSum += Float(rgba[i + 2]) / 255.0
        }
        return SIMD3<Float>(rSum / total, gSum / total, bSum / total)
    }
}

// MARK: - 真机视频帧回调（实时监看 + ETTR 高光保护 + Eye-AF 眼部追焦）

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let rawCI = CIImage(cvPixelBuffer: pixelBuffer)
        let maxLongEdge: CGFloat = 960.0
        let longest = max(rawCI.extent.width, rawCI.extent.height)
        let previewCI: CIImage
        if longest > maxLongEdge {
            let scale = maxLongEdge / longest
            previewCI = rawCI.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        } else {
            previewCI = rawCI
        }

        guard let previewCG = videoState.ciContext.createCGImage(previewCI, from: previewCI.extent) else { return }

        let snapshot = videoState.stepFrame()
        let tick = snapshot.tick
        let computeHist = (tick % 6 == 1)
        let analyzed: ViewfinderAnalysisResult?
        if !snapshot.isLiveBulb, let processor {
            analyzed = processor.analyzeViewfinder(
                frame: previewCG,
                zebraEnabled: snapshot.zebraEnabled,
                zebraPhase: snapshot.zebraPhase,
                peakingEnabled: snapshot.peakingEnabled,
                computeHistogram: computeHist
            )
        } else {
            analyzed = nil
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.consumeHardwareVideoFrame(previewCG, analyzed: analyzed, computeHist: computeHist, tick: tick)
        }
    }

    private func consumeHardwareVideoFrame(
        _ cgImage: CGImage,
        analyzed: ViewfinderAnalysisResult?,
        computeHist: Bool,
        tick: Int
    ) {
        latestRawVideoFrame = cgImage

        if let device = currentDevice {
            liveISO = device.iso
            liveShutterSeconds = max(device.exposureDuration.seconds, 1.0 / 8000.0)
            liveLensPosition = device.lensPosition
            let gains = device.deviceWhiteBalanceGains
            let clamped = AVCaptureDevice.WhiteBalanceGains(
                redGain: min(max(gains.redGain, 1.0), device.maxWhiteBalanceGain),
                greenGain: min(max(gains.greenGain, 1.0), device.maxWhiteBalanceGain),
                blueGain: min(max(gains.blueGain, 1.0), device.maxWhiteBalanceGain)
            )
            let tt = device.temperatureAndTintValues(for: clamped)
            if tt.temperature.isFinite {
                liveKelvin = Int(min(max(tt.temperature, 2000), 10000))
            }
            // 半自动档（ISO优先 / 快门优先）每 10 帧跟随环境光平滑追平曝光
            if (exposureProgram == .isoPriority || exposureProgram == .shutterPriority) && !isAEAFLocked && tick % 10 == 0 {
                applyHardwareSettings()
            }
        }

        if case .liveBulb = activityState { return }

        if let analyzed {
            viewfinderImage = analyzed.displayImage
            if computeHist {
                liveHistogram = analyzed.histogram
                highlightClippedRatio = analyzed.highlightClippedRatio
                applyETTRIfNeeded(clippedRatio: analyzed.highlightClippedRatio)
            }
        } else {
            viewfinderImage = cgImage
        }

        if eyeAFEnabled && !isManualFocus && !isAEAFLocked && tick % 20 == 0 {
            detectEyeFocusPoint(in: cgImage)
        }
    }

    /// ETTR 向右曝光高光保护：自动/半自动模式下检测到 RAW 通道出现过曝剪切时微收负向曝光补偿
    private func applyETTRIfNeeded(clippedRatio: Float) {
        guard ettrHighlightProtection, exposureProgram.usesExposureBias, !isAEAFLocked, let device = currentDevice else { return }
        if clippedRatio > 0.008 && exposureBiasEV > -2.0 {
            let safeBias = max(exposureBiasEV - 0.3, device.minExposureTargetBias)
            sessionQueue.async {
                do {
                    try device.lockForConfiguration()
                    device.setExposureTargetBias(safeBias, completionHandler: nil)
                    device.unlockForConfiguration()
                } catch {}
            }
        }
    }

    private func detectEyeFocusPoint(in image: CGImage) {
        Task.detached { [weak self] in
            let request = VNDetectFaceLandmarksRequest()
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try? handler.perform([request])
            guard let face = request.results?.first else {
                await MainActor.run { self?.detectedEyePointNormalized = nil }
                return
            }
            let box = face.boundingBox
            let eyeCenter: CGPoint
            if let leftEye = face.landmarks?.leftEye?.normalizedPoints.first {
                eyeCenter = CGPoint(
                    x: box.minX + leftEye.x * box.width,
                    y: 1.0 - (box.minY + leftEye.y * box.height)
                )
            } else {
                eyeCenter = CGPoint(x: box.midX, y: 1.0 - box.midY)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.detectedEyePointNormalized = eyeCenter
                if !self.isManualFocus, let dev = self.currentDevice {
                    self.sessionQueue.async {
                        do {
                            try dev.lockForConfiguration()
                            if dev.isFocusPointOfInterestSupported {
                                dev.focusPointOfInterest = eyeCenter
                            }
                            dev.unlockForConfiguration()
                        } catch {}
                    }
                }
            }
        }
    }
}

// MARK: - 后台视频队列线程安全状态盒

private final class VideoPipelineState: @unchecked Sendable {
    internal struct FrameSnapshot: Sendable {
        internal let tick: Int
        internal let zebraEnabled: Bool
        internal let peakingEnabled: Bool
        internal let zebraPhase: Float
        internal let isLiveBulb: Bool
    }

    internal let ciContext: CIContext = CIContext(options: [.cacheIntermediates: false])
    private let lock: NSLock = NSLock()
    private var zebraEnabled: Bool = true
    private var peakingEnabled: Bool = false
    private var zebraPhase: Float = 0
    private var frameCounter: Int = 0
    private var isLiveBulb: Bool = false

    internal init() {}

    internal func update(zebra: Bool, peaking: Bool, isLiveBulb: Bool) {
        lock.lock()
        self.zebraEnabled = zebra
        self.peakingEnabled = peaking
        self.isLiveBulb = isLiveBulb
        lock.unlock()
    }

    internal func stepFrame() -> FrameSnapshot {
        lock.lock()
        frameCounter += 1
        zebraPhase = (zebraPhase + 0.8).truncatingRemainder(dividingBy: 12.0)
        let snap = FrameSnapshot(
            tick: frameCounter,
            zebraEnabled: zebraEnabled,
            peakingEnabled: peakingEnabled,
            zebraPhase: zebraPhase,
            isLiveBulb: isLiveBulb
        )
        lock.unlock()
        return snap
    }
}

// MARK: - 一次性 Continuation 线程安全闸门（用于对焦马达到位超时保护）

private final class ContinuationGate: @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    internal init(continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    internal func resumeOnce() {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }
}

// MARK: - 单次 RAW DNG 拍照回调封装

private final class SingleRawPhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private let completion: @Sendable (CameraController.HardwareRawCaptureResult?) -> Void
    private var didDeliver: Bool = false
    private var retainedSelf: SingleRawPhotoCaptureDelegate?

    internal init(completion: @escaping @Sendable (CameraController.HardwareRawCaptureResult?) -> Void) {
        self.completion = completion
        super.init()
    }

    internal func retainUntilFinished() {
        lock.lock()
        retainedSelf = self
        lock.unlock()
    }

    internal func failImmediately() {
        deliver(result: nil, releaseSelf: true)
    }

    internal func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        guard error == nil, photo.isRawPhoto, let dngData = photo.fileDataRepresentation() else { return }

        let dims = photo.resolvedSettings.photoDimensions
        var depthBmp: TIFFCodec.Bitmap?
        if let depthData = photo.depthData {
            let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
            depthBmp = Self.depthBufferTo16BitBitmap(converted.depthDataMap)
        }

        deliver(
            result: CameraController.HardwareRawCaptureResult(
                dngData: dngData,
                width: Int(dims.width),
                height: Int(dims.height),
                depthBitmap: depthBmp
            ),
            releaseSelf: false
        )
    }

    internal func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        deliver(result: nil, releaseSelf: true)
    }

    private func deliver(result: CameraController.HardwareRawCaptureResult?, releaseSelf: Bool) {
        lock.lock()
        let shouldCall = !didDeliver
        if shouldCall {
            didDeliver = true
        }
        let cb = completion
        if releaseSelf {
            retainedSelf = nil
        }
        lock.unlock()
        if shouldCall {
            cb(result)
        }
    }

    private static func depthBufferTo16BitBitmap(_ pixelBuffer: CVPixelBuffer) -> TIFFCodec.Bitmap? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
              let bmp = TIFFCodec.Bitmap(width: w, height: h, bitsPerComponent: 16, hasAlpha: false, space: space) else {
            return nil
        }
        let rowFloats = CVPixelBufferGetBytesPerRow(pixelBuffer) / MemoryLayout<Float>.stride
        let src = base.assumingMemoryBound(to: Float.self)
        let dst = bmp.data.mutableBytes.assumingMemoryBound(to: UInt16.self)

        for y in 0..<h {
            for x in 0..<w {
                let meters = src[y * rowFloats + x]
                let norm = meters.isFinite ? min(max(meters / 6.0, 0), 1) : 1.0
                let v = UInt16(clamping: Int((1.0 - norm) * 65535.0)).littleEndian
                let idx = (y * w + x) * 4
                dst[idx] = v
                dst[idx + 1] = v
                dst[idx + 2] = v
                dst[idx + 3] = 0xFFFF
            }
        }
        return bmp
    }
}

// MARK: - 单次全分辨率防抖静态拍照回调封装

private final class SingleProcessedPhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private let maxLongEdge: Int
    private let completion: @Sendable (CGImage?) -> Void
    private var didDeliver: Bool = false
    private var retainedSelf: SingleProcessedPhotoCaptureDelegate?

    internal init(maxLongEdge: Int, completion: @escaping @Sendable (CGImage?) -> Void) {
        self.maxLongEdge = maxLongEdge
        self.completion = completion
        super.init()
    }

    internal func retainUntilFinished() {
        lock.lock()
        retainedSelf = self
        lock.unlock()
    }

    internal func failImmediately() {
        deliver(image: nil, releaseSelf: true)
    }

    internal func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let cgImage = CameraController.decodeUprightCGImage(from: data, maxLongEdge: maxLongEdge) else {
            return
        }
        deliver(image: cgImage, releaseSelf: false)
    }

    internal func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        deliver(image: nil, releaseSelf: true)
    }

    private func deliver(image: CGImage?, releaseSelf: Bool) {
        lock.lock()
        let shouldCall = !didDeliver
        if shouldCall {
            didDeliver = true
        }
        let cb = completion
        if releaseSelf {
            retainedSelf = nil
        }
        lock.unlock()
        if shouldCall {
            cb(image)
        }
    }
}

// MARK: - 硬件曝光包围连拍回调封装

private final class BracketPhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private let evOffsets: [Float]
    private let maxLongEdge: Int
    private let completion: @Sendable ([(evOffset: Float, image: CGImage)]) -> Void
    private var imagesByIndex: [CGImage?]
    private var fallbackCursor: Int = 0
    private var didFinish: Bool = false
    private var retainedSelf: BracketPhotoCaptureDelegate?

    internal init(
        evOffsets: [Float],
        maxLongEdge: Int,
        completion: @escaping @Sendable ([(evOffset: Float, image: CGImage)]) -> Void
    ) {
        self.evOffsets = evOffsets
        self.maxLongEdge = maxLongEdge
        self.completion = completion
        self.imagesByIndex = [CGImage?](repeating: nil, count: evOffsets.count)
        super.init()
    }

    internal func retainUntilFinished() {
        lock.lock()
        retainedSelf = self
        lock.unlock()
    }

    internal func failImmediately() {
        finish()
    }

    internal func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let cgImage = CameraController.decodeUprightCGImage(from: data, maxLongEdge: maxLongEdge) else {
            return
        }

        lock.lock()
        if !didFinish && !evOffsets.isEmpty {
            let seqIdx = photo.sequenceCount - 1
            if seqIdx >= 0 && seqIdx < imagesByIndex.count && imagesByIndex[seqIdx] == nil {
                imagesByIndex[seqIdx] = cgImage
            } else if fallbackCursor < imagesByIndex.count {
                while fallbackCursor < imagesByIndex.count && imagesByIndex[fallbackCursor] != nil {
                    fallbackCursor += 1
                }
                if fallbackCursor < imagesByIndex.count {
                    imagesByIndex[fallbackCursor] = cgImage
                    fallbackCursor += 1
                }
            }
        }
        lock.unlock()
    }

    internal func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        finish()
    }

    private func finish() {
        lock.lock()
        if didFinish {
            retainedSelf = nil
            lock.unlock()
            return
        }
        didFinish = true
        var ordered: [(evOffset: Float, image: CGImage)] = []
        ordered.reserveCapacity(evOffsets.count)
        for idx in 0..<evOffsets.count {
            if let img = imagesByIndex[idx] {
                ordered.append((evOffset: evOffsets[idx], image: img))
            }
        }
        let cb = completion
        retainedSelf = nil
        lock.unlock()
        cb(ordered)
    }
}
