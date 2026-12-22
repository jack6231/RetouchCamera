import CoreGraphics
import CoreImage
import Foundation
import Metal
import RetouchImaging
import simd
import Vision

/// 输入给多帧计算摄影管线的单帧图像及传感器先验姿态
public struct InputSensorFrame: @unchecked Sendable {
    public let image: CGImage
    public let evOffset: Float
    public let lensPosition: Float
    public let gyroShiftPrior: SIMD2<Float>
    public let angularSpeedDPS: Double

    public init(
        image: CGImage,
        evOffset: Float = 0,
        lensPosition: Float = 0.5,
        gyroShiftPrior: SIMD2<Float> = .zero,
        angularSpeedDPS: Double = 0
    ) {
        self.image = image
        self.evOffset = evOffset
        self.lensPosition = lensPosition
        self.gyroShiftPrior = gyroShiftPrior
        self.angularSpeedDPS = angularSpeedDPS
    }
}

/// 取景器实时分析结果（供斑马纹/峰值画面、三通道直方图及 ETTR 向右曝光测光共用）
public struct ViewfinderAnalysisResult: @unchecked Sendable {
    public let displayImage: CGImage
    public let histogram: Histogram
    public let highlightClippedRatio: Float

    public init(displayImage: CGImage, histogram: Histogram, highlightClippedRatio: Float) {
        self.displayImage = displayImage
        self.histogram = histogram
        self.highlightClippedRatio = highlightClippedRatio
    }
}

/// Metal 驱动的多帧计算摄影处理器（长曝光、曝光包围 HDR、对焦包围景深合成、像素位移超分、取景监看）
public final class MultiFrameProcessor: @unchecked Sendable {
    private struct ViewfinderOverlayUniforms {
        internal var zebraEnabled: UInt32
        internal var zebraThreshold: Float
        internal var zebraPhase: Float
        internal var peakingEnabled: UInt32
        internal var peakingThreshold: Float
    }

    private struct FrameWarpUniforms {
        internal var hRow0: SIMD4<Float>
        internal var hRow1: SIMD4<Float>
        internal var hRow2: SIMD4<Float>
        internal var frameIndex: Float
        internal var evWeightBias: Float
        internal var deghostEnabled: UInt32
        internal var outputScale: Float

        internal init(
            homography: simd_float3x3 = matrix_identity_float3x3,
            frameIndex: Float = 1.0,
            evWeightBias: Float = 0,
            deghostEnabled: UInt32 = 0,
            outputScale: Float = 1.0
        ) {
            self.hRow0 = SIMD4<Float>(homography.columns.0.x, homography.columns.1.x, homography.columns.2.x, 0)
            self.hRow1 = SIMD4<Float>(homography.columns.0.y, homography.columns.1.y, homography.columns.2.y, 0)
            self.hRow2 = SIMD4<Float>(homography.columns.0.z, homography.columns.1.z, homography.columns.2.z, 0)
            self.frameIndex = frameIndex
            self.evWeightBias = evWeightBias
            self.deghostEnabled = deghostEnabled
            self.outputScale = outputScale
        }
    }

    public enum ProcessorError: Error {
        case metalUnavailable
        case emptyFrames
        case textureCreationFailed
        case bitmapAllocationFailed
    }

    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let monitorPipeline: MTLComputePipelineState
    private let longExpMeanPipeline: MTLComputePipelineState
    private let longExpTrailsPipeline: MTLComputePipelineState
    private let longExpMedianPipeline: MTLComputePipelineState
    private let exposureBracketPipeline: MTLComputePipelineState
    private let focusStackWinnerPipeline: MTLComputePipelineState
    private let focusStackFinalizePipeline: MTLComputePipelineState
    private let pixelShiftPipeline: MTLComputePipelineState
    private let finalizePipeline: MTLComputePipelineState
    private let sRGBSpace: CGColorSpace

    public init() throws {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            throw ProcessorError.metalUnavailable
        }
        let library = try dev.makeLibrary(source: CameraShaderSource.msl, options: nil)
        self.device = dev
        self.commandQueue = queue
        self.sRGBSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        func makePSO(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw ProcessorError.metalUnavailable
            }
            return try dev.makeComputePipelineState(function: fn)
        }

        self.monitorPipeline = try makePSO("viewfinderMonitorKernel")
        self.longExpMeanPipeline = try makePSO("longExposureMeanKernel")
        self.longExpTrailsPipeline = try makePSO("longExposureLightTrailsKernel")
        self.longExpMedianPipeline = try makePSO("longExposureMedianKernel")
        self.exposureBracketPipeline = try makePSO("exposureBracketReferenceHDRKernel")
        self.focusStackWinnerPipeline = try makePSO("focusStackWinnerKernel")
        self.focusStackFinalizePipeline = try makePSO("focusStackFinalizeKernel")
        self.pixelShiftPipeline = try makePSO("pixelShiftAccumulateKernel")
        self.finalizePipeline = try makePSO("finalizeWeightedStackKernel")
    }

    // MARK: - 1. 取景器实时监看（RAW 斑马纹 + 峰值对焦 + RGB 直方图）

    public func analyzeViewfinder(
        frame: CGImage,
        zebraEnabled: Bool,
        zebraThreshold: Float = 0.975,
        zebraPhase: Float = 0,
        peakingEnabled: Bool,
        peakingThreshold: Float = 0.20,
        computeHistogram: Bool = true
    ) -> ViewfinderAnalysisResult {
        let histSample = computeHistogram ? Self.computeHistogramAndClip(from: frame, clipThreshold: 249) : (nil, Float(0))
        let histogram = histSample.0 ?? Histogram(rgba: [0, 0, 0, 255])

        guard zebraEnabled || peakingEnabled,
              let inTex = try? makeInputTexture(from: frame),
              let outTex = makeTexture(width: frame.width, height: frame.height, format: .rgba8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return ViewfinderAnalysisResult(displayImage: frame, histogram: histogram, highlightClippedRatio: histSample.1)
        }

        var uniforms = ViewfinderOverlayUniforms(
            zebraEnabled: zebraEnabled ? 1 : 0,
            zebraThreshold: zebraThreshold,
            zebraPhase: zebraPhase,
            peakingEnabled: peakingEnabled ? 1 : 0,
            peakingThreshold: peakingThreshold
        )
        enc.setComputePipelineState(monitorPipeline)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&uniforms, length: MemoryLayout<ViewfinderOverlayUniforms>.stride, index: 0)
        dispatch2D(encoder: enc, pipeline: monitorPipeline, width: frame.width, height: frame.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        let outImage = makeCGImage8(from: outTex) ?? frame
        return ViewfinderAnalysisResult(displayImage: outImage, histogram: histogram, highlightClippedRatio: histSample.1)
    }

    // MARK: - 2. 单帧转 16-bit 无损 TIFF 位图

    public func convertSingleFrameTo16Bit(_ image: CGImage) throws -> TIFFCodec.Bitmap {
        let inTex = try makeInputTexture(from: image)
        guard let accumTex = makeTexture(width: image.width, height: image.height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let prevTex = makeTexture(width: image.width, height: image.height, format: .rgba32Float, usage: [.shaderRead]),
              let liveTex = makeTexture(width: image.width, height: image.height, format: .rgba8Unorm, usage: [.shaderWrite]),
              let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            throw ProcessorError.textureCreationFailed
        }

        var uniforms = FrameWarpUniforms(
            homography: matrix_identity_float3x3,
            frameIndex: 1.0,
            evWeightBias: 0,
            deghostEnabled: 0,
            outputScale: 1.0
        )
        enc.setComputePipelineState(longExpMeanPipeline)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(prevTex, index: 1)
        enc.setTexture(accumTex, index: 2)
        enc.setTexture(liveTex, index: 3)
        enc.setBytes(&uniforms, length: MemoryLayout<FrameWarpUniforms>.stride, index: 0)
        dispatch2D(encoder: enc, pipeline: longExpMeanPipeline, width: image.width, height: image.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        return try finalizeTo16BitBitmap(accumTexture: accumTex, divisorOverride: 1.0)
    }

    // MARK: - 3. 长曝光多帧堆栈（支持 Live Bulb 实时逐帧显影回调）

    public func stackLongExposure(
        frames: [InputSensorFrame],
        mode: LongExposureStackMode,
        onLivePreview: ((CGImage, Int) -> Void)? = nil
    ) throws -> TIFFCodec.Bitmap {
        guard let first = frames.first else { throw ProcessorError.emptyFrames }
        let width = first.image.width
        let height = first.image.height

        if mode == .crowdRemovalMedian {
            return try stackMedian(frames: frames, onLivePreview: onLivePreview)
        }

        guard var accumA = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var accumB = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let liveTex = makeTexture(width: width, height: height, format: .rgba8Unorm, usage: [.shaderWrite, .shaderRead]) else {
            throw ProcessorError.textureCreationFailed
        }

        let pipeline = (mode == .silkyWaterMean) ? longExpMeanPipeline : longExpTrailsPipeline

        for (index, frame) in frames.enumerated() {
            let inTex = try makeInputTexture(from: frame.image)
            let homography: simd_float3x3 = (index == 0)
                ? matrix_identity_float3x3
                : Self.estimateHomography(from: first.image, to: frame.image, prior: frame.gyroShiftPrior)
            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                throw ProcessorError.textureCreationFailed
            }
            var uniforms = FrameWarpUniforms(
                homography: homography,
                frameIndex: Float(index + 1),
                evWeightBias: 0,
                deghostEnabled: 0,
                outputScale: 1.0
            )
            enc.setComputePipelineState(pipeline)
            enc.setTexture(inTex, index: 0)
            enc.setTexture(accumA, index: 1)
            enc.setTexture(accumB, index: 2)
            enc.setTexture(liveTex, index: 3)
            enc.setBytes(&uniforms, length: MemoryLayout<FrameWarpUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: pipeline, width: width, height: height)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()

            swap(&accumA, &accumB)
            if let onLivePreview, let preview = makeCGImage8(from: liveTex) {
                onLivePreview(preview, index + 1)
            }
        }

        let divisor: Float = (mode == .silkyWaterMean) ? Float(frames.count) : 1.0
        return try finalizeTo16BitBitmap(accumTexture: accumA, divisorOverride: divisor)
    }

    // MARK: - 4. 曝光包围（AEB）锚点锁定抗鬼影 16-bit HDR 融合

    public func mergeExposureBracket(frames: [InputSensorFrame]) throws -> TIFFCodec.Bitmap {
        guard !frames.isEmpty else { throw ProcessorError.emptyFrames }
        let anchorIndex = Self.selectAnchorFrameIndex(in: frames)
        let anchorFrame = frames[anchorIndex]
        let width = anchorFrame.image.width
        let height = anchorFrame.image.height
        let anchorTex = try makeInputTexture(from: anchorFrame.image)

        guard var accumA = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var accumB = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]) else {
            throw ProcessorError.textureCreationFailed
        }

        // 第 1 遍：以最接近 0 EV 的最清晰锚点帧初始化参考权重
        do {
            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                throw ProcessorError.textureCreationFailed
            }
            var initUniforms = FrameWarpUniforms(
                homography: matrix_identity_float3x3,
                frameIndex: 1.0,
                evWeightBias: 0,
                deghostEnabled: 1,
                outputScale: 1.0
            )
            enc.setComputePipelineState(exposureBracketPipeline)
            enc.setTexture(anchorTex, index: 0)
            enc.setTexture(anchorTex, index: 1)
            enc.setTexture(accumA, index: 2)
            enc.setTexture(accumB, index: 3)
            enc.setBytes(&initUniforms, length: MemoryLayout<FrameWarpUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: exposureBracketPipeline, width: width, height: height)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            swap(&accumA, &accumB)
        }

        // 后续各曝光帧通过 8-DOF 单应性对齐至锚点帧，仅在高光/暗部区域按需融合
        var passIndex: Float = 2.0
        for (index, frame) in frames.enumerated() where index != anchorIndex {
            let curTex = try makeInputTexture(from: frame.image)
            let homography = Self.estimateHomography(
                from: anchorFrame.image,
                to: frame.image,
                prior: frame.gyroShiftPrior - anchorFrame.gyroShiftPrior
            )
            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                throw ProcessorError.textureCreationFailed
            }
            var uniforms = FrameWarpUniforms(
                homography: homography,
                frameIndex: passIndex,
                evWeightBias: frame.evOffset - anchorFrame.evOffset,
                deghostEnabled: 1,
                outputScale: 1.0
            )
            enc.setComputePipelineState(exposureBracketPipeline)
            enc.setTexture(anchorTex, index: 0)
            enc.setTexture(curTex, index: 1)
            enc.setTexture(accumA, index: 2)
            enc.setTexture(accumB, index: 3)
            enc.setBytes(&uniforms, length: MemoryLayout<FrameWarpUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: exposureBracketPipeline, width: width, height: height)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            swap(&accumA, &accumB)
            passIndex += 1.0
        }

        return try finalizeTo16BitBitmap(accumTexture: accumA, divisorOverride: nil)
    }

    // MARK: - 5. 对焦包围（Focus Stacking）链式单应性对齐 + 赢家通吃锐利高频合成

    public func mergeFocusStack(
        frames: [InputSensorFrame],
        compensateBreathing: Bool = true
    ) throws -> TIFFCodec.Bitmap {
        guard let first = frames.first else { throw ProcessorError.emptyFrames }
        let width = first.image.width
        let height = first.image.height
        let homographies = Self.estimateChainHomographies(frames: frames, compensateBreathing: compensateBreathing)

        guard var bestA = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var bestB = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var baseA = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var baseB = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let out16Tex = makeTexture(width: width, height: height, format: .rgba16Unorm, usage: [.shaderWrite, .shaderRead]) else {
            throw ProcessorError.textureCreationFailed
        }

        for (index, frame) in frames.enumerated() {
            let inTex = try makeInputTexture(from: frame.image)
            let homography = index < homographies.count ? homographies[index] : matrix_identity_float3x3

            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                throw ProcessorError.textureCreationFailed
            }
            var uniforms = FrameWarpUniforms(
                homography: homography,
                frameIndex: Float(index + 1),
                evWeightBias: 0,
                deghostEnabled: 0,
                outputScale: 1.0
            )
            enc.setComputePipelineState(focusStackWinnerPipeline)
            enc.setTexture(inTex, index: 0)
            enc.setTexture(bestA, index: 1)
            enc.setTexture(baseA, index: 2)
            enc.setTexture(bestB, index: 3)
            enc.setTexture(baseB, index: 4)
            enc.setBytes(&uniforms, length: MemoryLayout<FrameWarpUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: focusStackWinnerPipeline, width: width, height: height)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()

            swap(&bestA, &bestB)
            swap(&baseA, &baseB)
        }

        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            throw ProcessorError.textureCreationFailed
        }
        enc.setComputePipelineState(focusStackFinalizePipeline)
        enc.setTexture(bestA, index: 0)
        enc.setTexture(baseA, index: 1)
        enc.setTexture(out16Tex, index: 2)
        dispatch2D(encoder: enc, pipeline: focusStackFinalizePipeline, width: width, height: height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        return try copy16BitTextureToBitmap(out16Tex)
    }

    // MARK: - 6. 像素位移（Pixel Shift）8-DOF 单应性超分 + 动态鬼影剔除

    public func mergePixelShift(
        frames: [InputSensorFrame],
        settings: PixelShiftSettings
    ) throws -> TIFFCodec.Bitmap {
        guard let first = frames.first else { throw ProcessorError.emptyFrames }
        let scale = settings.outputScale.scaleFactor
        let outW = first.image.width * scale
        let outH = first.image.height * scale
        let refTex = try makeInputTexture(from: first.image)

        guard var accumA = makeTexture(width: outW, height: outH, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var accumB = makeTexture(width: outW, height: outH, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]) else {
            throw ProcessorError.textureCreationFailed
        }

        for (index, frame) in frames.enumerated() {
            let curTex = (index == 0) ? refTex : try makeInputTexture(from: frame.image)
            let homography: simd_float3x3 = (index == 0)
                ? matrix_identity_float3x3
                : Self.estimateHomography(from: first.image, to: frame.image, prior: frame.gyroShiftPrior)

            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                throw ProcessorError.textureCreationFailed
            }
            var uniforms = FrameWarpUniforms(
                homography: homography,
                frameIndex: Float(index + 1),
                evWeightBias: 0,
                deghostEnabled: settings.deghostingEnabled ? 1 : 0,
                outputScale: Float(scale)
            )
            enc.setComputePipelineState(pixelShiftPipeline)
            enc.setTexture(refTex, index: 0)
            enc.setTexture(curTex, index: 1)
            enc.setTexture(accumA, index: 2)
            enc.setTexture(accumB, index: 3)
            enc.setBytes(&uniforms, length: MemoryLayout<FrameWarpUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: pixelShiftPipeline, width: outW, height: outH)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            swap(&accumA, &accumB)
        }

        return try finalizeTo16BitBitmap(accumTexture: accumA, divisorOverride: nil)
    }

    // MARK: - 7. 幸运成像清晰度评分与手抖模糊帧剔除

    public static func computeSharpnessScore(for image: CGImage) -> Float {
        let imgW = image.width
        let imgH = image.height
        guard imgW >= 3, imgH >= 3 else { return 0 }

        // 对大图取中心 320×320 裁剪后下采样至 160×160（既保留手抖模糊特征又抑制像素级噪点）；小图 1:1 评估
        let cropW: Int
        let cropH: Int
        if imgW > 320 || imgH > 320 {
            cropW = min(imgW, 320)
            cropH = min(imgH, 320)
        } else {
            cropW = min(imgW, 160)
            cropH = min(imgH, 160)
        }
        let cropRect = CGRect(
            x: (imgW - cropW) / 2,
            y: (imgH - cropH) / 2,
            width: cropW,
            height: cropH
        )
        let workingImage = image.cropping(to: cropRect) ?? image
        let sampleW = min(cropW, 160)
        let sampleH = min(cropH, 160)
        guard sampleW >= 3, sampleH >= 3 else { return 0 }

        var gray = [UInt8](repeating: 0, count: sampleW * sampleH)
        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &gray,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }
        ctx.interpolationQuality = .medium
        ctx.draw(workingImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var sum: Double = 0
        var sumSq: Double = 0
        var count = 0
        let inv255 = 1.0 / 255.0

        for y in 1..<(sampleH - 1) {
            let row = y * sampleW
            let upRow = (y - 1) * sampleW
            let downRow = (y + 1) * sampleW
            for x in 1..<(sampleW - 1) {
                let c = Double(gray[row + x]) * inv255
                let l = Double(gray[row + x - 1]) * inv255
                let r = Double(gray[row + x + 1]) * inv255
                let u = Double(gray[upRow + x]) * inv255
                let d = Double(gray[downRow + x]) * inv255
                let lap = 4.0 * c - l - r - u - d
                sum += lap
                sumSq += lap * lap
                count += 1
            }
        }

        guard count > 0 else { return 0 }
        let mean = sum / Double(count)
        let variance = max(sumSq / Double(count) - mean * mean, 0)
        return Float(variance)
    }

    public static func filterShakyFrames(
        _ frames: [InputSensorFrame],
        maxAngularSpeedDPS: Double = 3.5,
        minRelativeSharpness: Float = 0.58
    ) -> (kept: [InputSensorFrame], rejectedCount: Int) {
        guard !frames.isEmpty else { return ([], 0) }
        if frames.count == 1 {
            return (frames, 0)
        }

        let sharpnesses = frames.map { computeSharpnessScore(for: $0.image) }
        var bestIndex = 0
        for i in 1..<frames.count {
            if sharpnesses[i] > sharpnesses[bestIndex] + 1e-7 ||
                (abs(sharpnesses[i] - sharpnesses[bestIndex]) <= 1e-7 && frames[i].angularSpeedDPS < frames[bestIndex].angularSpeedDPS) {
                bestIndex = i
            }
        }

        if frames.count <= 2 {
            let extremeLimit = maxAngularSpeedDPS * 1.5
            let kept = frames.filter { $0.angularSpeedDPS <= extremeLimit }
            if kept.isEmpty {
                return ([frames[bestIndex]], frames.count - 1)
            }
            return (kept, frames.count - kept.count)
        }

        var steadyPeak: Float = -1
        for i in 0..<frames.count where frames[i].angularSpeedDPS <= maxAngularSpeedDPS {
            steadyPeak = max(steadyPeak, sharpnesses[i])
        }
        let peakSharpness = (steadyPeak >= 0) ? steadyPeak : (sharpnesses.max() ?? 0)
        let sharpnessFloor = peakSharpness * minRelativeSharpness

        var kept: [InputSensorFrame] = []
        kept.reserveCapacity(frames.count)
        for i in 0..<frames.count {
            if frames[i].angularSpeedDPS <= maxAngularSpeedDPS && sharpnesses[i] >= sharpnessFloor {
                kept.append(frames[i])
            }
        }

        if kept.isEmpty {
            kept.append(frames[bestIndex])
        }
        return (kept, frames.count - kept.count)
    }

    // MARK: - 8. 8-DOF Vision 单应性配准与相邻链式配准

    public static func estimateHomography(
        from reference: CGImage,
        to target: CGImage,
        prior: SIMD2<Float> = .zero
    ) -> simd_float3x3 {
        let refW = reference.width
        let refH = reference.height
        let targetW = target.width
        let targetH = target.height
        guard refW >= 16, refH >= 16, targetW >= 16, targetH >= 16 else {
            return translationHomography(estimateSubpixelShift(from: reference, to: target, prior: prior))
        }

        let request = VNHomographicImageRegistrationRequest(targetedCGImage: target, options: [:])
        let handler = VNImageRequestHandler(cgImage: reference, options: [:])
        do {
            try handler.perform([request])
            if let observation = request.results?.first as? VNImageHomographicAlignmentObservation {
                let warpBL = observation.warpTransform
                let flipRef = simd_float3x3(
                    SIMD3<Float>(1, 0, 0),
                    SIMD3<Float>(0, -1, 0),
                    SIMD3<Float>(0, Float(refH - 1), 1)
                )
                let flipTarget = simd_float3x3(
                    SIMD3<Float>(1, 0, 0),
                    SIMD3<Float>(0, -1, 0),
                    SIMD3<Float>(0, Float(targetH - 1), 1)
                )
                // Vision 的 warpTransform 将 targeted(target) 的左下原点坐标映射至 handler(reference) 的左下原点坐标；
                // 转为左上原点并求逆，即得到 Metal 着色器所需的 reference(目标网格) -> target(源纹理) 反向单应性 invH。
                let forwardTL = flipRef * warpBL * flipTarget
                let detFwd = simd_determinant(forwardTL)
                if detFwd.isFinite && abs(detFwd) > 1e-4 {
                    let rawInv = forwardTL.inverse
                    if let normalized = normalizeHomography(rawInv),
                       isValidHomography(normalized, width: refW, height: refH, maxCornerRatio: 0.14) {
                        return normalized
                    }
                }
            }
        } catch {
            // Vision 配准不可用或纹理不足时无缝退化为亚像素平移配准
        }

        let fallbackShift = estimateSubpixelShift(from: reference, to: target, prior: prior)
        return translationHomography(fallbackShift)
    }

    public static func estimateChainHomographies(
        frames: [InputSensorFrame],
        compensateBreathing: Bool
    ) -> [simd_float3x3] {
        guard let first = frames.first else { return [] }
        let width = first.image.width
        let height = first.image.height
        var chain: [simd_float3x3] = [matrix_identity_float3x3]
        chain.reserveCapacity(frames.count)

        for k in 1..<frames.count {
            let prevFrame = frames[k - 1]
            let curFrame = frames[k]
            let stepPrior = curFrame.gyroShiftPrior - prevFrame.gyroShiftPrior
            var stepH = estimateHomography(from: prevFrame.image, to: curFrame.image, prior: stepPrior)

            if compensateBreathing {
                let scaleX = hypot(stepH.columns.0.x, stepH.columns.0.y)
                let scaleY = hypot(stepH.columns.1.x, stepH.columns.1.y)
                let measuredScale = 0.5 * (scaleX + scaleY)
                if abs(measuredScale - 1.0) < 0.002 {
                    let breathingScale = FocusBracketingPlanner.estimatedBreathingScale(
                        from: prevFrame.lensPosition,
                        to: curFrame.lensPosition
                    )
                    if abs(breathingScale - 1.0) > 1e-4 {
                        let invScale = 1.0 / max(breathingScale, 0.85)
                        let breathingMatrix = centeredScaleHomography(scale: invScale, width: width, height: height)
                        stepH = breathingMatrix * stepH
                    }
                }
            }

            let composedRaw = stepH * chain[k - 1]
            if let composed = normalizeHomography(composedRaw),
               isValidHomography(composed, width: width, height: height, maxCornerRatio: 0.22) {
                chain.append(composed)
            } else {
                let directH = estimateHomography(from: first.image, to: curFrame.image, prior: curFrame.gyroShiftPrior)
                chain.append(directH)
            }
        }

        return chain
    }

    // MARK: - 9. 亚像素位移对齐估计（中心块 SAD + 抛物线亚像素拟合）

    internal struct LumaPatch: Sendable {
        internal let size: Int
        internal let scaleToFullX: Float
        internal let scaleToFullY: Float
        internal let values: [Float]
    }

    internal static func extractDownsampledLumaPatch(from image: CGImage, patchSize: Int = 96) -> LumaPatch {
        var rgba = [UInt8](repeating: 0, count: patchSize * patchSize * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(
            data: &rgba,
            width: patchSize,
            height: patchSize,
            bitsPerComponent: 8,
            bytesPerRow: patchSize * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: patchSize, height: patchSize))
        }
        var luma = [Float](repeating: 0, count: patchSize * patchSize)
        for i in 0..<(patchSize * patchSize) {
            let base = i * 4
            luma[i] = (0.2126 * Float(rgba[base]) + 0.7152 * Float(rgba[base + 1]) + 0.0722 * Float(rgba[base + 2])) / 255.0
        }
        return LumaPatch(
            size: patchSize,
            scaleToFullX: Float(image.width) / Float(patchSize),
            scaleToFullY: Float(image.height) / Float(patchSize),
            values: luma
        )
    }

    public static func estimateSubpixelShift(
        from reference: CGImage,
        to target: CGImage,
        prior: SIMD2<Float> = .zero
    ) -> SIMD2<Float> {
        let refPatch = extractDownsampledLumaPatch(from: reference)
        return estimateSubpixelShift(refPatch: refPatch, targetImage: target, prior: prior)
    }

    internal static func estimateSubpixelShift(
        refPatch: LumaPatch,
        targetImage: CGImage,
        prior: SIMD2<Float>
    ) -> SIMD2<Float> {
        let curPatch = extractDownsampledLumaPatch(from: targetImage, patchSize: refPatch.size)
        let n = refPatch.size
        let margin = 10
        let maxSearch = 6

        func cost(dx: Int, dy: Int) -> Float {
            var sad: Float = 0
            var count: Int = 0
            for y in margin..<(n - margin) {
                let ty = y + dy
                guard ty >= 0 && ty < n else { continue }
                for x in margin..<(n - margin) {
                    let tx = x + dx
                    guard tx >= 0 && tx < n else { continue }
                    sad += abs(refPatch.values[y * n + x] - curPatch.values[ty * n + tx])
                    count += 1
                }
            }
            return count > 0 ? sad / Float(count) : Float.greatestFiniteMagnitude
        }

        var bestDX = 0
        var bestDY = 0
        var bestScore = Float.greatestFiniteMagnitude
        for dy in -maxSearch...maxSearch {
            for dx in -maxSearch...maxSearch {
                let c = cost(dx: dx, dy: dy)
                if c < bestScore {
                    bestScore = c
                    bestDX = dx
                    bestDY = dy
                }
            }
        }

        // 抛物线三点亚像素插值
        var subX = Float(bestDX)
        if abs(bestDX) < maxSearch {
            let cL = cost(dx: bestDX - 1, dy: bestDY)
            let cR = cost(dx: bestDX + 1, dy: bestDY)
            let denom = 2.0 * (cL - 2.0 * bestScore + cR)
            if abs(denom) > 1e-5 {
                subX += clampFloat((cL - cR) / denom, -0.5, 0.5)
            }
        }

        var subY = Float(bestDY)
        if abs(bestDY) < maxSearch {
            let cU = cost(dx: bestDX, dy: bestDY - 1)
            let cD = cost(dx: bestDX, dy: bestDY + 1)
            let denom = 2.0 * (cU - 2.0 * bestScore + cD)
            if abs(denom) > 1e-5 {
                subY += clampFloat((cU - cD) / denom, -0.5, 0.5)
            }
        }

        let estimated = SIMD2<Float>(subX * refPatch.scaleToFullX, subY * refPatch.scaleToFullY)
        if simd_length(prior) > 0.001 && bestScore > 0.14 {
            return estimated * 0.65 + prior * 0.35
        }
        return estimated
    }

    // MARK: - Private Homography & Anchor Helpers

    private static func selectAnchorFrameIndex(in frames: [InputSensorFrame]) -> Int {
        var bestIndex = 0
        var bestEV = abs(frames[0].evOffset)
        var bestSharpness = computeSharpnessScore(for: frames[0].image)

        for i in 1..<frames.count {
            let ev = abs(frames[i].evOffset)
            if ev < bestEV - 1e-3 {
                bestIndex = i
                bestEV = ev
                bestSharpness = computeSharpnessScore(for: frames[i].image)
            } else if abs(ev - bestEV) <= 1e-3 {
                let score = computeSharpnessScore(for: frames[i].image)
                if score > bestSharpness {
                    bestIndex = i
                    bestSharpness = score
                }
            }
        }
        return bestIndex
    }

    private static func translationHomography(_ shift: SIMD2<Float>) -> simd_float3x3 {
        simd_float3x3(
            SIMD3<Float>(1, 0, 0),
            SIMD3<Float>(0, 1, 0),
            SIMD3<Float>(shift.x, shift.y, 1)
        )
    }

    private static func centeredScaleHomography(scale: Float, width: Int, height: Int) -> simd_float3x3 {
        let cx = Float(width) * 0.5
        let cy = Float(height) * 0.5
        return simd_float3x3(
            SIMD3<Float>(scale, 0, 0),
            SIMD3<Float>(0, scale, 0),
            SIMD3<Float>((1.0 - scale) * cx, (1.0 - scale) * cy, 1)
        )
    }

    private static func normalizeHomography(_ matrix: simd_float3x3) -> simd_float3x3? {
        let w = matrix.columns.2.z
        guard w.isFinite, abs(w) > 1e-5 else { return nil }
        let invW = 1.0 / w
        let normalized = simd_float3x3(
            matrix.columns.0 * invW,
            matrix.columns.1 * invW,
            matrix.columns.2 * invW
        )
        let entries: [Float] = [
            normalized.columns.0.x, normalized.columns.0.y, normalized.columns.0.z,
            normalized.columns.1.x, normalized.columns.1.y, normalized.columns.1.z,
            normalized.columns.2.x, normalized.columns.2.y, normalized.columns.2.z
        ]
        guard entries.allSatisfy(\.isFinite) else { return nil }
        return normalized
    }

    private static func isValidHomography(
        _ matrix: simd_float3x3,
        width: Int,
        height: Int,
        maxCornerRatio: Float
    ) -> Bool {
        let det = simd_determinant(matrix)
        guard det.isFinite, det > 0, abs(det) >= 0.65, abs(det) <= 1.55 else {
            return false
        }

        let maxX = Float(max(width - 1, 1))
        let maxY = Float(max(height - 1, 1))
        let maxShiftX = Float(width) * maxCornerRatio
        let maxShiftY = Float(height) * maxCornerRatio

        let corners: [SIMD3<Float>] = [
            SIMD3<Float>(0, 0, 1),
            SIMD3<Float>(maxX, 0, 1),
            SIMD3<Float>(0, maxY, 1),
            SIMD3<Float>(maxX, maxY, 1)
        ]

        for corner in corners {
            let warped = matrix * corner
            guard warped.z.isFinite, warped.z > 0.2 else { return false }
            let wx = warped.x / warped.z
            let wy = warped.y / warped.z
            guard wx.isFinite, wy.isFinite else { return false }
            if abs(wx - corner.x) >= maxShiftX || abs(wy - corner.y) >= maxShiftY {
                return false
            }
        }
        return true
    }

    // MARK: - Private Metal Helpers

    private func stackMedian(
        frames: [InputSensorFrame],
        onLivePreview: ((CGImage, Int) -> Void)?
    ) throws -> TIFFCodec.Bitmap {
        let sliceFrames = Array(frames.prefix(15))
        let width = sliceFrames[0].image.width
        let height = sliceFrames[0].image.height

        let arrayDesc = MTLTextureDescriptor()
        arrayDesc.textureType = .type2DArray
        arrayDesc.pixelFormat = .rgba8Unorm
        arrayDesc.width = width
        arrayDesc.height = height
        arrayDesc.arrayLength = sliceFrames.count
        arrayDesc.usage = [.shaderRead]
        guard let texArray = device.makeTexture(descriptor: arrayDesc),
              let out16Tex = makeTexture(width: width, height: height, format: .rgba16Unorm, usage: [.shaderWrite, .shaderRead]) else {
            throw ProcessorError.textureCreationFailed
        }

        for (index, frame) in sliceFrames.enumerated() {
            let rgba = Self.extractRGBA8(from: frame.image)
            rgba.withUnsafeBytes { raw in
                if let ptr = raw.baseAddress {
                    texArray.replace(
                        region: MTLRegionMake2D(0, 0, width, height),
                        mipmapLevel: 0,
                        slice: index,
                        withBytes: ptr,
                        bytesPerRow: width * 4,
                        bytesPerImage: width * height * 4
                    )
                }
            }
            onLivePreview?(frame.image, index + 1)
        }

        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            throw ProcessorError.textureCreationFailed
        }
        var countU32 = UInt32(sliceFrames.count)
        enc.setComputePipelineState(longExpMedianPipeline)
        enc.setTexture(texArray, index: 0)
        enc.setTexture(out16Tex, index: 1)
        enc.setBytes(&countU32, length: MemoryLayout<UInt32>.stride, index: 0)
        dispatch2D(encoder: enc, pipeline: longExpMedianPipeline, width: width, height: height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        return try copy16BitTextureToBitmap(out16Tex)
    }

    private func finalizeTo16BitBitmap(accumTexture: MTLTexture, divisorOverride: Float?) throws -> TIFFCodec.Bitmap {
        let w = accumTexture.width
        let h = accumTexture.height
        guard let out16Tex = makeTexture(width: w, height: h, format: .rgba16Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            throw ProcessorError.textureCreationFailed
        }

        _ = divisorOverride
        enc.setComputePipelineState(finalizePipeline)
        enc.setTexture(accumTexture, index: 0)
        enc.setTexture(out16Tex, index: 1)
        dispatch2D(encoder: enc, pipeline: finalizePipeline, width: w, height: h)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        return try copy16BitTextureToBitmap(out16Tex)
    }

    private func copy16BitTextureToBitmap(_ tex16: MTLTexture) throws -> TIFFCodec.Bitmap {
        let w = tex16.width
        let h = tex16.height
        guard let bitmap = TIFFCodec.Bitmap(
            width: w,
            height: h,
            bitsPerComponent: 16,
            hasAlpha: false,
            space: sRGBSpace
        ) else {
            throw ProcessorError.bitmapAllocationFailed
        }
        tex16.getBytes(
            bitmap.data.mutableBytes,
            bytesPerRow: bitmap.bytesPerRow,
            from: MTLRegionMake2D(0, 0, w, h),
            mipmapLevel: 0
        )
        return bitmap
    }

    private func makeInputTexture(from image: CGImage) throws -> MTLTexture {
        let w = image.width
        let h = image.height
        guard let tex = makeTexture(width: w, height: h, format: .rgba8Unorm, usage: [.shaderRead]) else {
            throw ProcessorError.textureCreationFailed
        }
        let rgba = Self.extractRGBA8(from: image)
        rgba.withUnsafeBytes { buf in
            if let base = buf.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 4)
            }
        }
        return tex
    }

    private func makeTexture(width: Int, height: Int, format: MTLPixelFormat, usage: MTLTextureUsage) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = usage
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)
    }

    private func makeCGImage8(from texture: MTLTexture) -> CGImage? {
        let w = texture.width
        let h = texture.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { buf in
            if let base = buf.baseAddress {
                texture.getBytes(base, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: sRGBSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private func dispatch2D(encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let threadW = min(16, pipeline.threadExecutionWidth)
        let threadH = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / max(threadW, 1)))
        let threadsPerGroup = MTLSize(width: threadW, height: threadH, depth: 1)
        let groups = MTLSize(
            width: (width + threadW - 1) / threadW,
            height: (height + threadH - 1) / threadH,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
    }

    private static func extractRGBA8(from image: CGImage) -> [UInt8] {
        let w = image.width
        let h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return rgba
    }

    private static func computeHistogramAndClip(from image: CGImage, clipThreshold: UInt8) -> (Histogram, Float) {
        let sampleW = min(image.width, 160)
        let sampleH = min(image.height, 120)
        var rgba = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(
            data: &rgba,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
        }
        var clipped = 0
        let total = sampleW * sampleH
        for i in stride(from: 0, to: rgba.count - 3, by: 4) {
            if rgba[i] >= clipThreshold || rgba[i + 1] >= clipThreshold || rgba[i + 2] >= clipThreshold {
                clipped += 1
            }
        }
        let ratio = total > 0 ? Float(clipped) / Float(total) : 0
        return (Histogram(rgba: rgba, bins: 64), ratio)
    }

    private static func clampFloat(_ v: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(v, lo), hi)
    }
}
