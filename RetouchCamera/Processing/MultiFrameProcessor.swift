import CoreGraphics
import CoreImage
import Foundation
import Metal
import RetouchImaging
import simd

/// 输入给多帧计算摄影管线的单帧图像及传感器先验姿态
public struct InputSensorFrame: @unchecked Sendable {
    public let image: CGImage
    public let evOffset: Float
    public let lensPosition: Float
    public let gyroShiftPrior: SIMD2<Float>

    public init(
        image: CGImage,
        evOffset: Float = 0,
        lensPosition: Float = 0.5,
        gyroShiftPrior: SIMD2<Float> = .zero
    ) {
        self.image = image
        self.evOffset = evOffset
        self.lensPosition = lensPosition
        self.gyroShiftPrior = gyroShiftPrior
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
        internal var shiftPixels: SIMD2<Float>
        internal var breathingScale: Float
        internal var frameIndex: Float
        internal var evWeightBias: Float
        internal var deghostEnabled: UInt32
        internal var outputScale: Float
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
    private let focusStackPipeline: MTLComputePipelineState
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
        self.exposureBracketPipeline = try makePSO("exposureBracketAccumulateKernel")
        self.focusStackPipeline = try makePSO("focusStackAccumulateKernel")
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
            shiftPixels: .zero,
            breathingScale: 1.0,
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
        let refLuma = Self.extractDownsampledLumaPatch(from: first.image)

        if mode == .crowdRemovalMedian {
            return try stackMedian(frames: frames, refLuma: refLuma, onLivePreview: onLivePreview)
        }

        guard var accumA = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var accumB = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let liveTex = makeTexture(width: width, height: height, format: .rgba8Unorm, usage: [.shaderWrite, .shaderRead]) else {
            throw ProcessorError.textureCreationFailed
        }

        let pipeline = (mode == .silkyWaterMean) ? longExpMeanPipeline : longExpTrailsPipeline

        for (index, frame) in frames.enumerated() {
            let inTex = try makeInputTexture(from: frame.image)
            let shift = (index == 0) ? .zero : Self.estimateSubpixelShift(refPatch: refLuma, targetImage: frame.image, prior: frame.gyroShiftPrior)
            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                throw ProcessorError.textureCreationFailed
            }
            var uniforms = FrameWarpUniforms(
                shiftPixels: shift,
                breathingScale: 1.0,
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

    // MARK: - 4. 曝光包围（AEB）16-bit HDR 融合

    public func mergeExposureBracket(frames: [InputSensorFrame]) throws -> TIFFCodec.Bitmap {
        guard let first = frames.first else { throw ProcessorError.emptyFrames }
        let width = first.image.width
        let height = first.image.height
        let midIndex = frames.count / 2
        let refLuma = Self.extractDownsampledLumaPatch(from: frames[midIndex].image)

        guard var accumA = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var accumB = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]) else {
            throw ProcessorError.textureCreationFailed
        }

        for (index, frame) in frames.enumerated() {
            let inTex = try makeInputTexture(from: frame.image)
            let shift = (index == midIndex) ? .zero : Self.estimateSubpixelShift(refPatch: refLuma, targetImage: frame.image, prior: frame.gyroShiftPrior)
            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                throw ProcessorError.textureCreationFailed
            }
            var uniforms = FrameWarpUniforms(
                shiftPixels: shift,
                breathingScale: 1.0,
                frameIndex: Float(index + 1),
                evWeightBias: frame.evOffset,
                deghostEnabled: 0,
                outputScale: 1.0
            )
            enc.setComputePipelineState(exposureBracketPipeline)
            enc.setTexture(inTex, index: 0)
            enc.setTexture(accumA, index: 1)
            enc.setTexture(accumB, index: 2)
            enc.setBytes(&uniforms, length: MemoryLayout<FrameWarpUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: exposureBracketPipeline, width: width, height: height)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            swap(&accumA, &accumB)
        }

        return try finalizeTo16BitBitmap(accumTexture: accumA, divisorOverride: nil)
    }

    // MARK: - 5. 对焦包围（Focus Stacking）呼吸效应补偿 + 全景深合成

    public func mergeFocusStack(
        frames: [InputSensorFrame],
        compensateBreathing: Bool = true
    ) throws -> TIFFCodec.Bitmap {
        guard let first = frames.first else { throw ProcessorError.emptyFrames }
        let width = first.image.width
        let height = first.image.height
        let refLensPos = first.lensPosition
        let refLuma = Self.extractDownsampledLumaPatch(from: first.image)

        guard var accumA = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var accumB = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]) else {
            throw ProcessorError.textureCreationFailed
        }

        for (index, frame) in frames.enumerated() {
            let inTex = try makeInputTexture(from: frame.image)
            let shift = (index == 0) ? .zero : Self.estimateSubpixelShift(refPatch: refLuma, targetImage: frame.image, prior: frame.gyroShiftPrior)
            let breathing = compensateBreathing
                ? FocusBracketingPlanner.estimatedBreathingScale(from: refLensPos, to: frame.lensPosition)
                : 1.0

            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                throw ProcessorError.textureCreationFailed
            }
            var uniforms = FrameWarpUniforms(
                shiftPixels: shift,
                breathingScale: breathing,
                frameIndex: Float(index + 1),
                evWeightBias: 0,
                deghostEnabled: 0,
                outputScale: 1.0
            )
            enc.setComputePipelineState(focusStackPipeline)
            enc.setTexture(inTex, index: 0)
            enc.setTexture(accumA, index: 1)
            enc.setTexture(accumB, index: 2)
            enc.setBytes(&uniforms, length: MemoryLayout<FrameWarpUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: focusStackPipeline, width: width, height: height)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            swap(&accumA, &accumB)
        }

        return try finalizeTo16BitBitmap(accumTexture: accumA, divisorOverride: nil)
    }

    // MARK: - 6. 像素位移（Pixel Shift）亚像素超分 + 动态鬼影剔除

    public func mergePixelShift(
        frames: [InputSensorFrame],
        settings: PixelShiftSettings
    ) throws -> TIFFCodec.Bitmap {
        guard let first = frames.first else { throw ProcessorError.emptyFrames }
        let scale = settings.outputScale.scaleFactor
        let outW = first.image.width * scale
        let outH = first.image.height * scale
        let refTex = try makeInputTexture(from: first.image)
        let refLuma = Self.extractDownsampledLumaPatch(from: first.image)

        guard var accumA = makeTexture(width: outW, height: outH, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              var accumB = makeTexture(width: outW, height: outH, format: .rgba32Float, usage: [.shaderRead, .shaderWrite]) else {
            throw ProcessorError.textureCreationFailed
        }

        for (index, frame) in frames.enumerated() {
            let curTex = (index == 0) ? refTex : try makeInputTexture(from: frame.image)
            let shift = (index == 0)
                ? .zero
                : Self.estimateSubpixelShift(refPatch: refLuma, targetImage: frame.image, prior: frame.gyroShiftPrior)

            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                throw ProcessorError.textureCreationFailed
            }
            var uniforms = FrameWarpUniforms(
                shiftPixels: shift,
                breathingScale: 1.0,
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

    // MARK: - 亚像素位移对齐估计（中心块 SAD + 抛物线亚像素拟合）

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

    // MARK: - Private Metal Helpers

    private func stackMedian(
        frames: [InputSensorFrame],
        refLuma: LumaPatch,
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
