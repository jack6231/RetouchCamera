import CoreGraphics
import Foundation
import Metal
@testable import RetouchCamera
import RetouchImaging
import RetouchModel
import simd
import XCTest

internal final class MultiFrameProcessorTests: XCTestCase {

    // MARK: - Viewfinder Monitor (RAW Zebra & Focus Peaking)

    internal func testAnalyzeViewfinderZebraAndFocusPeaking() throws {
        let processor = try makeProcessor()
        let width = 64
        let height = 64

        // 1. Clipped top half (254, 254, 254 >= 250) + unclipped bottom half (100, 100, 100)
        let zebraSource = try makeSyntheticCGImage(width: width, height: height) { _, y in
            if y < height / 2 {
                return (254, 254, 254)
            }
            return (100, 100, 100)
        }

        let zebraResult = processor.analyzeViewfinder(
            frame: zebraSource,
            zebraEnabled: true,
            zebraThreshold: 0.975,
            zebraPhase: 0,
            peakingEnabled: false,
            computeHistogram: true
        )

        XCTAssertGreaterThan(zebraResult.highlightClippedRatio, 0.40)

        let zebraPixels = extractRGB8(from: zebraResult.displayImage)
        var alteredClippedCount = 0
        var darkStripeCount = 0
        var yellowStripeCount = 0
        for y in 2..<(height / 2 - 2) {
            for x in 2..<(width - 2) {
                let rgb = pixel8(in: zebraPixels, width: width, x: x, y: y)
                if rgb.b < 80 {
                    alteredClippedCount += 1
                }
                if rgb.r < 50 && rgb.g < 50 && rgb.b < 50 {
                    darkStripeCount += 1
                } else if rgb.r > 220 && rgb.g > 180 && rgb.b < 60 {
                    yellowStripeCount += 1
                }
            }
        }
        XCTAssertGreaterThan(alteredClippedCount, 500, "Zebra overlay must alter clipped pixels (>= 250)")
        XCTAssertGreaterThan(darkStripeCount, 100, "Zebra pattern must include dark diagonal stripes")
        XCTAssertGreaterThan(yellowStripeCount, 100, "Zebra pattern must include yellow warning stripes")

        let unclippedSample = pixel8(in: zebraPixels, width: width, x: 32, y: 48)
        XCTAssertEqual(Double(unclippedSample.r), 100.0, accuracy: 3.0)
        XCTAssertEqual(Double(unclippedSample.g), 100.0, accuracy: 3.0)
        XCTAssertEqual(Double(unclippedSample.b), 100.0, accuracy: 3.0)

        // 2. Sharp vertical step edge at x == 32 for Focus Peaking
        let edgeSource = try makeSyntheticCGImage(width: width, height: height) { x, _ in
            x < width / 2 ? (32, 32, 32) : (208, 208, 208)
        }

        let peakingResult = processor.analyzeViewfinder(
            frame: edgeSource,
            zebraEnabled: false,
            peakingEnabled: true,
            peakingThreshold: 0.20,
            computeHistogram: false
        )

        let peakingPixels = extractRGB8(from: peakingResult.displayImage)
        let edgeLeft = pixel8(in: peakingPixels, width: width, x: width / 2 - 1, y: height / 2)
        let edgeRight = pixel8(in: peakingPixels, width: width, x: width / 2, y: height / 2)
        let flatInterior = pixel8(in: peakingPixels, width: width, x: 10, y: height / 2)

        // Peaking blends strong red-orange highlight onto high-gradient Sobel edge pixels
        XCTAssertGreaterThan(Int(edgeLeft.r) - Int(edgeLeft.b), 140)
        XCTAssertGreaterThan(Int(edgeRight.r) - Int(edgeRight.b), 140)
        XCTAssertEqual(Double(flatInterior.r), Double(flatInterior.b), accuracy: 2.0)
    }

    // MARK: - Subpixel Alignment Estimation

    internal func testEstimateSubpixelShiftFindsKnownTranslation() throws {
        _ = try makeProcessor()
        let expectedDX: Float = 4.0
        let expectedDY: Float = -3.0

        for dimension in [96, 144] {
            let scale = Float(dimension) / 96.0
            let reference = try makeSyntheticCGImage(width: dimension, height: dimension) { x, y in
                let v = Self.richFeatureValue(x: Float(x) / scale, y: Float(y) / scale)
                return (v, v, v)
            }
            let shifted = try makeSyntheticCGImage(width: dimension, height: dimension) { x, y in
                let v = Self.richFeatureValue(
                    x: (Float(x) - expectedDX) / scale,
                    y: (Float(y) - expectedDY) / scale
                )
                return (v, v, v)
            }

            let estimated = MultiFrameProcessor.estimateSubpixelShift(from: reference, to: shifted)
            XCTAssertEqual(estimated.x, expectedDX, accuracy: 0.55, "Shift X mismatch at \(dimension)x\(dimension)")
            XCTAssertEqual(estimated.y, expectedDY, accuracy: 0.55, "Shift Y mismatch at \(dimension)x\(dimension)")
        }
    }

    // MARK: - Long Exposure Stacking (Mean, Light Trails Max, Crowd Removal Median)

    internal func testStackLongExposureModesAndCrowdRemovalMedianEliminatesTransientBlock() throws {
        let processor = try makeProcessor()
        let width = 64
        let height = 64
        let patchRange = 24..<40

        var frames: [InputSensorFrame] = []
        for frameIndex in 0..<5 {
            let img = try makeSyntheticCGImage(width: width, height: height) { x, y in
                if patchRange.contains(x) && patchRange.contains(y) {
                    // Frame 2 (only 1 of 5 frames) has a bright transient moving object
                    if frameIndex == 2 {
                        return (248, 240, 220)
                    }
                    return (45, 60, 75)
                }
                return Self.anchorBackgroundRGB(x: x, y: y)
            }
            frames.append(InputSensorFrame(image: img))
        }

        // 1. Crowd removal median: transient bright block in 1 of 5 frames must be completely eliminated
        var medianPreviewCallbacks = 0
        let medianBitmap = try processor.stackLongExposure(
            frames: frames,
            mode: .crowdRemovalMedian,
            onLivePreview: { _, _ in medianPreviewCallbacks += 1 }
        )
        XCTAssertEqual(medianBitmap.bitsPerComponent, 16)
        XCTAssertEqual(medianBitmap.width, width)
        XCTAssertEqual(medianBitmap.height, height)
        XCTAssertEqual(medianPreviewCallbacks, 5)

        let medianCenter = pixel16Normalized(in: medianBitmap, x: 32, y: 32)
        XCTAssertEqual(medianCenter.r, 45.0 / 255.0, accuracy: 0.015)
        XCTAssertEqual(medianCenter.g, 60.0 / 255.0, accuracy: 0.015)
        XCTAssertEqual(medianCenter.b, 75.0 / 255.0, accuracy: 0.015)

        // 2. Silky water mean: blends the 1 bright frame with 4 dark frames (~ (4 * 45 + 248) / 5 = 85.6)
        var meanPreviewCallbacks = 0
        let meanBitmap = try processor.stackLongExposure(
            frames: frames,
            mode: .silkyWaterMean,
            onLivePreview: { _, _ in meanPreviewCallbacks += 1 }
        )
        XCTAssertEqual(meanBitmap.bitsPerComponent, 16)
        XCTAssertEqual(meanPreviewCallbacks, 5)

        let meanCenter = pixel16Normalized(in: meanBitmap, x: 32, y: 32)
        let expectedMeanR = (4.0 * 45.0 + 248.0) / (5.0 * 255.0)
        XCTAssertEqual(meanCenter.r, expectedMeanR, accuracy: 0.03)
        XCTAssertGreaterThan(meanCenter.r, medianCenter.r + 0.10)

        // 3. Light trails max: retains bright highlight streak from the transient frame
        let trailsBitmap = try processor.stackLongExposure(
            frames: frames,
            mode: .lightTrailsMax
        )
        XCTAssertEqual(trailsBitmap.bitsPerComponent, 16)

        let trailsCenter = pixel16Normalized(in: trailsBitmap, x: 32, y: 32)
        XCTAssertGreaterThan(trailsCenter.r, 0.90)
        XCTAssertGreaterThan(trailsCenter.r, meanCenter.r + 0.45)
    }

    // MARK: - Exposure Bracket (AEB HDR)

    internal func testMergeExposureBracketProduces16BitHDRBitmap() throws {
        let processor = try makeProcessor()
        let width = 64
        let height = 64

        // High-contrast structural cross ensures exact 2D shift alignment across -2 / 0 / +2 EV frames,
        // while bottom-left holds bright highlight detail and bottom-right holds deep shadow detail.
        let darkFrame = try makeSyntheticCGImage(width: width, height: height) { x, y in
            if (28..<34).contains(x) || (28..<34).contains(y) {
                return (6, 6, 6)
            }
            if y < 28 {
                return (195, 195, 195)
            }
            let block = ((x / 4 + y / 4) % 2 == 0) ? 22 : -22
            if x < 28 {
                let v = UInt8(clamping: 136 + block)
                return (v, UInt8(clamping: 142 + block), UInt8(clamping: 150 + block))
            } else {
                return (3, 3, 3)
            }
        }

        let normalFrame = try makeSyntheticCGImage(width: width, height: height) { x, y in
            if (28..<34).contains(x) || (28..<34).contains(y) {
                return (18, 18, 18)
            }
            if y < 28 {
                return (244, 244, 244)
            }
            let block = ((x / 4 + y / 4) % 2 == 0) ? 6 : -6
            if x < 28 {
                let v = UInt8(clamping: 248 + block)
                return (v, v, v)
            } else {
                let v = UInt8(clamping: 22 + block)
                return (v, v, v)
            }
        }

        let brightFrame = try makeSyntheticCGImage(width: width, height: height) { x, y in
            if (28..<34).contains(x) || (28..<34).contains(y) {
                return (52, 52, 52)
            }
            if y < 28 {
                return (255, 255, 255)
            }
            let block = ((x / 4 + y / 4) % 2 == 0) ? 22 : -22
            if x < 28 {
                return (255, 255, 255)
            } else {
                let v = UInt8(clamping: 136 + block)
                return (UInt8(clamping: 144 + block), v, UInt8(clamping: 128 + block))
            }
        }

        let merged = try processor.mergeExposureBracket(frames: [
            InputSensorFrame(image: darkFrame, evOffset: -2.0),
            InputSensorFrame(image: normalFrame, evOffset: 0.0),
            InputSensorFrame(image: brightFrame, evOffset: 2.0)
        ])

        XCTAssertEqual(merged.bitsPerComponent, 16)
        XCTAssertEqual(merged.width, width)
        XCTAssertEqual(merged.height, height)

        let leftBrightCell = pixel16Normalized(in: merged, x: 14, y: 42)
        let leftDarkCell = pixel16Normalized(in: merged, x: 18, y: 42)
        let rightBrightCell = pixel16Normalized(in: merged, x: 42, y: 42)
        let rightDarkCell = pixel16Normalized(in: merged, x: 46, y: 42)

        // Both highlight quadrant and shadow quadrant remain unclipped and preserve block detail
        XCTAssertLessThan(leftBrightCell.r, 0.90)
        XCTAssertGreaterThan(rightDarkCell.r, 0.20)
        XCTAssertGreaterThan(abs(leftBrightCell.r - leftDarkCell.r), 0.06)
        XCTAssertGreaterThan(abs(rightBrightCell.r - rightDarkCell.r), 0.06)
    }

    // MARK: - Focus Stacking

    internal func testMergeFocusStackPreservesHighContrastInBothHalves() throws {
        let processor = try makeProcessor()
        let width = 64
        let height = 64

        // Shared center alignment cross + 2x2 high-frequency texture on left/right halves
        let sharpValue: (Int, Int) -> UInt8 = { x, y in
            if (29..<35).contains(x) || (29..<35).contains(y) {
                return ((x + y) < 64) ? 24 : 232
            }
            return (((x / 2) + (y / 2)) % 2 == 0) ? 204 : 56
        }
        let blurredValue: (Int, Int) -> UInt8 = { x, y in
            if (29..<35).contains(x) || (29..<35).contains(y) {
                return ((x + y) < 64) ? 24 : 232
            }
            return 130
        }

        // Frame A: left half sharp, right half blurred
        let nearFrameImage = try makeSyntheticCGImage(width: width, height: height) { x, y in
            let v = (x < width / 2) ? sharpValue(x, y) : blurredValue(x, y)
            return (v, v, v)
        }

        // Frame B: left half blurred, right half sharp
        let farFrameImage = try makeSyntheticCGImage(width: width, height: height) { x, y in
            let v = (x < width / 2) ? blurredValue(x, y) : sharpValue(x, y)
            return (v, v, v)
        }

        let nearBaseline = try processor.convertSingleFrameTo16Bit(nearFrameImage)
        let farBaseline = try processor.convertSingleFrameTo16Bit(farFrameImage)

        let nearRightBlurContrast = meanLocalContrast16(in: nearBaseline, xRange: 40..<56, yRange: 38..<56)
        let farLeftBlurContrast = meanLocalContrast16(in: farBaseline, xRange: 8..<24, yRange: 38..<56)
        XCTAssertLessThan(nearRightBlurContrast, 0.02)
        XCTAssertLessThan(farLeftBlurContrast, 0.02)

        let stacked = try processor.mergeFocusStack(
            frames: [
                InputSensorFrame(image: nearFrameImage, lensPosition: 0.25),
                InputSensorFrame(image: farFrameImage, lensPosition: 0.35)
            ],
            compensateBreathing: true
        )

        XCTAssertEqual(stacked.bitsPerComponent, 16)
        XCTAssertEqual(stacked.width, width)
        XCTAssertEqual(stacked.height, height)

        let mergedLeftContrast = meanLocalContrast16(in: stacked, xRange: 8..<24, yRange: 38..<56)
        let mergedRightContrast = meanLocalContrast16(in: stacked, xRange: 40..<56, yRange: 38..<56)

        XCTAssertGreaterThan(mergedLeftContrast, 0.30, "Left half must retain sharp foreground contrast")
        XCTAssertGreaterThan(mergedRightContrast, 0.30, "Right half must retain sharp background contrast")
    }

    // MARK: - Pixel Shift Super-Resolution & 1x True Color

    internal func testMergePixelShiftSuperRes2xAndTrueColor1xDimensions() throws {
        let processor = try makeProcessor()
        let width = 48
        let height = 36

        let subpixelOffsets: [SIMD2<Float>] = [
            SIMD2<Float>(0.0, 0.0),
            SIMD2<Float>(0.5, 0.0),
            SIMD2<Float>(0.0, 0.5),
            SIMD2<Float>(0.5, 0.5),
            SIMD2<Float>(0.25, 0.25),
            SIMD2<Float>(-0.25, 0.25),
            SIMD2<Float>(0.25, -0.25),
            SIMD2<Float>(-0.25, -0.25)
        ]

        var frames: [InputSensorFrame] = []
        for shift in subpixelOffsets {
            let img = try makeSyntheticCGImage(width: width, height: height) { x, y in
                let v = Self.richFeatureValue(x: Float(x) - shift.x, y: Float(y) - shift.y)
                return (v, UInt8(clamping: Int(v) / 2 + 40), v)
            }
            frames.append(InputSensorFrame(image: img, gyroShiftPrior: shift))
        }

        let superResBitmap = try processor.mergePixelShift(
            frames: frames,
            settings: PixelShiftSettings(frameCount: 8, outputScale: .superRes2x, deghostingEnabled: true)
        )
        XCTAssertEqual(superResBitmap.bitsPerComponent, 16)
        XCTAssertEqual(superResBitmap.width, width * 2)
        XCTAssertEqual(superResBitmap.height, height * 2)

        let trueColorBitmap = try processor.mergePixelShift(
            frames: frames,
            settings: PixelShiftSettings(frameCount: 8, outputScale: .trueColor1x, deghostingEnabled: true)
        )
        XCTAssertEqual(trueColorBitmap.bitsPerComponent, 16)
        XCTAssertEqual(trueColorBitmap.width, width)
        XCTAssertEqual(trueColorBitmap.height, height)
    }

    // MARK: - Lucky-Imaging Rejection, 8-DOF Homography & Winner-Takes-All Focus Stack

    internal func testFilterShakyFramesRejectsBlurredAndHighGyroFrames() throws {
        let width = 96
        let height = 96

        let sharpImage = try makeSyntheticCGImage(width: width, height: height) { x, y in
            let v: UInt8 = (((x / 4) + (y / 4)) % 2 == 0) ? 232 : 28
            return (v, v, v)
        }
        let blurredImage = try makeBoxBlurredCGImage(from: sharpImage, radius: 4)

        let sharpScore = MultiFrameProcessor.computeSharpnessScore(for: sharpImage)
        let blurredScore = MultiFrameProcessor.computeSharpnessScore(for: blurredImage)
        XCTAssertGreaterThan(sharpScore, blurredScore * 4.0, "Sharp frame must score far higher than blurred frame")

        let inputFrames: [InputSensorFrame] = [
            InputSensorFrame(image: sharpImage, evOffset: 0, angularSpeedDPS: 0.4),
            InputSensorFrame(image: sharpImage, evOffset: 0, angularSpeedDPS: 1.2),
            InputSensorFrame(image: blurredImage, evOffset: 0, angularSpeedDPS: 0.5),
            InputSensorFrame(image: sharpImage, evOffset: 0, angularSpeedDPS: 7.8)
        ]

        let filtered = MultiFrameProcessor.filterShakyFrames(
            inputFrames,
            maxAngularSpeedDPS: 3.5,
            minRelativeSharpness: 0.58
        )
        XCTAssertEqual(filtered.kept.count, 2, "Must keep only the 2 sharp steady frames")
        XCTAssertEqual(filtered.rejectedCount, 2, "Must reject 1 blurred frame and 1 high-gyro frame")
        XCTAssertTrue(filtered.kept.allSatisfy { $0.angularSpeedDPS <= 3.5 })

        // Fallback safety: if all frames exceed angular speed threshold, must still retain the single sharpest frame
        let allShaky: [InputSensorFrame] = [
            InputSensorFrame(image: blurredImage, angularSpeedDPS: 9.0),
            InputSensorFrame(image: sharpImage, angularSpeedDPS: 8.5),
            InputSensorFrame(image: blurredImage, angularSpeedDPS: 11.0)
        ]
        let fallbackResult = MultiFrameProcessor.filterShakyFrames(allShaky, maxAngularSpeedDPS: 3.5)
        XCTAssertEqual(fallbackResult.kept.count, 1)
        XCTAssertEqual(fallbackResult.rejectedCount, 2)
        XCTAssertEqual(fallbackResult.kept[0].angularSpeedDPS, 8.5, accuracy: 0.001)
    }

    internal func testEstimateHomographyRecoversRotationAndTranslation() throws {
        let width = 256
        let height = 256
        let cx = Float(width) * 0.5
        let cy = Float(height) * 0.5
        let angle: Float = 3.5 * .pi / 180.0
        let cosA = cos(angle)
        let sinA = sin(angle)
        let tx: Float = 6.0
        let ty: Float = -4.0

        let reference = try makeSyntheticCGImage(width: width, height: height) { x, y in
            let v = Self.homographyTestPattern(x: Float(x), y: Float(y))
            return (v, v, v)
        }
        let target = try makeSyntheticCGImage(width: width, height: height) { x, y in
            let dx = Float(x) - cx - tx
            let dy = Float(y) - cy - ty
            let rx = cosA * dx + sinA * dy + cx
            let ry = -sinA * dx + cosA * dy + cy
            let v = Self.homographyTestPattern(x: rx, y: ry)
            return (v, v, v)
        }

        let invH = MultiFrameProcessor.estimateHomography(from: reference, to: target)

        let entries: [Float] = [
            invH.columns.0.x, invH.columns.0.y, invH.columns.0.z,
            invH.columns.1.x, invH.columns.1.y, invH.columns.1.z,
            invH.columns.2.x, invH.columns.2.y, invH.columns.2.z
        ]
        XCTAssertTrue(entries.allSatisfy(\.isFinite), "Estimated homography entries must all be finite")
        let det = simd_determinant(invH)
        XCTAssertTrue(det >= 0.65 && det <= 1.55, "Estimated homography determinant must be well-conditioned: \(det)")

        let testPoints: [(Float, Float)] = [
            (66, 72),
            (184, 68),
            (128, 128),
            (74, 184),
            (186, 176)
        ]
        for (rx, ry) in testPoints {
            let expectedSX = cosA * (rx - cx) - sinA * (ry - cy) + cx + tx
            let expectedSY = sinA * (rx - cx) + cosA * (ry - cy) + cy + ty
            let warped = invH * SIMD3<Float>(rx, ry, 1)
            let wx = warped.x / warped.z
            let wy = warped.y / warped.z
            let error = hypot(wx - expectedSX, wy - expectedSY)
            XCTAssertLessThan(error, 1.5, "Homography residual too high at (\(rx), \(ry)): \(error)px")
        }
    }

    internal func testMergeFocusStackWinnerTakesAllPreservesSharpEdgeWithoutBlurring() throws {
        let processor = try makeProcessor()
        let width = 96
        let height = 96

        let sharpImage = try makeSyntheticCGImage(width: width, height: height) { x, y in
            if (44..<52).contains(x) || (44..<52).contains(y) {
                return ((x + y) < 96) ? (22, 22, 22) : (234, 234, 234)
            }
            let block: UInt8 = (((x / 3) + (y / 3)) % 2 == 0) ? 226 : 30
            return (block, block, block)
        }
        let blurredImage = try makeBoxBlurredCGImage(from: sharpImage, radius: 5)

        let sharpBaseline = try processor.convertSingleFrameTo16Bit(sharpImage)
        let blurredBaseline = try processor.convertSingleFrameTo16Bit(blurredImage)

        let baselineContrast = meanLocalContrast16(in: sharpBaseline, xRange: 12..<40, yRange: 12..<40)
        let blurredContrast = meanLocalContrast16(in: blurredBaseline, xRange: 12..<40, yRange: 12..<40)
        XCTAssertGreaterThan(baselineContrast, 0.45)
        XCTAssertLessThan(blurredContrast, baselineContrast * 0.30, "Blurred frames must be heavily out of focus")

        let stackFrames: [InputSensorFrame] = [
            InputSensorFrame(image: blurredImage, lensPosition: 0.20),
            InputSensorFrame(image: blurredImage, lensPosition: 0.35),
            InputSensorFrame(image: sharpImage, lensPosition: 0.50),
            InputSensorFrame(image: blurredImage, lensPosition: 0.65),
            InputSensorFrame(image: blurredImage, lensPosition: 0.80)
        ]

        let stacked = try processor.mergeFocusStack(frames: stackFrames, compensateBreathing: false)
        XCTAssertEqual(stacked.bitsPerComponent, 16)
        XCTAssertEqual(stacked.width, width)
        XCTAssertEqual(stacked.height, height)

        let mergedContrast = meanLocalContrast16(in: stacked, xRange: 12..<40, yRange: 12..<40)
        XCTAssertGreaterThanOrEqual(
            mergedContrast,
            baselineContrast * 0.90,
            "Winner-takes-all focus stack must retain near-100% sharp edge contrast without dilution from 4 blurred frames (merged=\(mergedContrast), baseline=\(baselineContrast))"
        )
    }

    // MARK: - Private Helpers

    private func makeProcessor() throws -> MultiFrameProcessor {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal system default device is unavailable on this host.")
        }
        return try MultiFrameProcessor()
    }

    private func makeSyntheticCGImage(
        width: Int,
        height: Int,
        pixelGenerator: (Int, Int) -> (UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = pixelGenerator(x, y)
                let base = (y * width + x) * 4
                bytes[base] = r
                bytes[base + 1] = g
                bytes[base + 2] = b
                bytes[base + 3] = 255
            }
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
    }

    private func extractRGB8(from image: CGImage) -> [UInt8] {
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

    private func pixel8(in rgba: [UInt8], width: Int, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let idx = (y * width + x) * 4
        return (rgba[idx], rgba[idx + 1], rgba[idx + 2])
    }

    private func pixel16Normalized(in bitmap: TIFFCodec.Bitmap, x: Int, y: Int) -> (r: Double, g: Double, b: Double) {
        let rowPtr = (bitmap.data.bytes + y * bitmap.bytesPerRow).assumingMemoryBound(to: UInt16.self)
        let base = x * 4
        let r = Double(UInt16(littleEndian: rowPtr[base])) / 65535.0
        let g = Double(UInt16(littleEndian: rowPtr[base + 1])) / 65535.0
        let b = Double(UInt16(littleEndian: rowPtr[base + 2])) / 65535.0
        return (r, g, b)
    }

    private func meanLocalContrast16(
        in bitmap: TIFFCodec.Bitmap,
        xRange: Range<Int>,
        yRange: Range<Int>
    ) -> Double {
        var diffSum = 0.0
        var count = 0
        for y in yRange {
            for x in xRange {
                let c = pixel16Normalized(in: bitmap, x: x, y: y).r
                let right = pixel16Normalized(in: bitmap, x: x + 2, y: y).r
                let down = pixel16Normalized(in: bitmap, x: x, y: y + 2).r
                diffSum += 0.5 * (abs(c - right) + abs(c - down))
                count += 1
            }
        }
        return count > 0 ? diffSum / Double(count) : 0.0
    }

    private static func richFeatureValue(x: Float, y: Float) -> UInt8 {
        let fx = Double(x)
        let fy = Double(y)
        let dx1 = (fx - 42.0) / 11.0
        let dy1 = (fy - 46.0) / 9.0
        let blob1 = 110.0 * exp(-(dx1 * dx1 + dy1 * dy1))

        let dx2 = (fx - 58.0) / 8.0
        let dy2 = (fy - 34.0) / 12.0
        let blob2 = 85.0 * exp(-(dx2 * dx2 + dy2 * dy2))

        let ripple = 28.0 * sin(fx * 0.21 + 0.4) * cos(fy * 0.17 - 0.3)
        let raw = 45.0 + blob1 + blob2 + ripple
        return UInt8(clamping: Int(raw.rounded()))
    }

    private static func anchorBackgroundRGB(x: Int, y: Int) -> (UInt8, UInt8, UInt8) {
        let v = richFeatureValue(x: Float(x), y: Float(y))
        return (v, UInt8(clamping: Int(v) / 2 + 30), UInt8(clamping: 220 - Int(v) / 2))
    }

    private static func homographyTestPattern(x: Float, y: Float) -> UInt8 {
        let sx = x / 1.28
        let sy = y / 1.28
        var v: Float = 52.0
        if sx >= 34 && sx <= 78 && sy >= 32 && sy <= 84 { v += 145.0 }
        if sx >= 122 && sx <= 176 && sy >= 28 && sy <= 62 { v += 130.0 }
        let d1 = hypot(sx - 62.0, sy - 142.0)
        if d1 < 24.0 { v += 155.0 }
        let d2 = hypot(sx - 146.0, sy - 136.0)
        if d2 < 28.0 && d2 > 11.0 { v += 150.0 }
        if sx >= 92 && sx <= 116 && sy >= 78 && sy <= 148 { v += 110.0 }
        if (sx + sy * 0.65) > 220.0 && (sx + sy * 0.65) < 236.0 { v += 95.0 }
        v += 18.0 * sin(sx * 0.13 + 0.5) * cos(sy * 0.17 - 0.2)
        return UInt8(clamping: Int(v.rounded()))
    }

    private func makeBoxBlurredCGImage(from image: CGImage, radius: Int) throws -> CGImage {
        let w = image.width
        let h = image.height
        let src = extractRGB8(from: image)
        let r = max(radius, 1)
        return try makeSyntheticCGImage(width: w, height: h) { x, y in
            var sumR = 0
            var sumG = 0
            var sumB = 0
            var count = 0
            let y0 = max(0, y - r)
            let y1 = min(h - 1, y + r)
            let x0 = max(0, x - r)
            let x1 = min(w - 1, x + r)
            for yy in y0...y1 {
                for xx in x0...x1 {
                    let base = (yy * w + xx) * 4
                    sumR += Int(src[base])
                    sumG += Int(src[base + 1])
                    sumB += Int(src[base + 2])
                    count += 1
                }
            }
            return (
                UInt8(clamping: sumR / max(count, 1)),
                UInt8(clamping: sumG / max(count, 1)),
                UInt8(clamping: sumB / max(count, 1))
            )
        }
    }
}
