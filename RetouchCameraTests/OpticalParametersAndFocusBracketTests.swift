import CoreGraphics
import Foundation
@testable import RetouchCamera
import RetouchImaging
import RetouchModel
import XCTest

internal final class OpticalParametersAndFocusBracketTests: XCTestCase {

    // MARK: - FocusBracketingPlanner Tests

    internal func testPlanPositionsStrictlyIncreasingPreservesEndpointsAndHandlesSwappedInputs() {
        let forwardSettings = FocusBracketSettings(
            nearLensPosition: 0.12,
            farLensPosition: 0.88,
            density: .standard
        )
        let forwardPositions = FocusBracketingPlanner.planPositions(settings: forwardSettings)

        XCTAssertGreaterThanOrEqual(forwardPositions.count, FocusBracketingPlanner.minFrames)
        XCTAssertLessThanOrEqual(forwardPositions.count, FocusBracketingPlanner.maxFrames)
        XCTAssertEqual(forwardPositions.first ?? -1, 0.12, accuracy: 1e-5)
        XCTAssertEqual(forwardPositions.last ?? -1, 0.88, accuracy: 1e-5)

        for index in 1..<forwardPositions.count {
            XCTAssertGreaterThan(
                forwardPositions[index],
                forwardPositions[index - 1],
                "Focus positions must strictly increase at index \(index)"
            )
        }

        let swappedSettings = FocusBracketSettings(
            nearLensPosition: 0.88,
            farLensPosition: 0.12,
            density: .standard
        )
        let swappedPositions = FocusBracketingPlanner.planPositions(settings: swappedSettings)

        XCTAssertEqual(swappedPositions.count, forwardPositions.count)
        for (lhs, rhs) in zip(forwardPositions, swappedPositions) {
            XCTAssertEqual(lhs, rhs, accuracy: 1e-5)
        }
    }

    internal func testPlanPositionsNonLinearOpticalDensityForegroundDenserThanBackground() {
        let fullSweep = FocusBracketingPlanner.planPositions(
            settings: FocusBracketSettings(
                nearLensPosition: 0.05,
                farLensPosition: 0.95,
                density: .standard
            )
        )

        var macroSteps: [Float] = []
        var hyperfocalSteps: [Float] = []

        for index in 0..<(fullSweep.count - 1) {
            let start = fullSweep[index]
            let step = fullSweep[index + 1] - start
            if (0.05...0.25).contains(start) {
                macroSteps.append(step)
            } else if (0.70...0.95).contains(start) {
                hyperfocalSteps.append(step)
            }
        }

        XCTAssertFalse(macroSteps.isEmpty)
        XCTAssertFalse(hyperfocalSteps.isEmpty)

        let maxMacroStep = macroSteps.max() ?? .greatestFiniteMagnitude
        let minHyperfocalStep = hyperfocalSteps.min() ?? 0
        XCTAssertLessThan(
            maxMacroStep,
            minHyperfocalStep,
            "Macro foreground steps (0.05...0.25) must be strictly smaller/denser than hyperfocal background steps (0.70...0.95)"
        )

        // Equal-span comparison: [0.05, 0.25] vs [0.75, 0.95] (both span 0.20)
        let macroSpanPositions = FocusBracketingPlanner.planPositions(
            settings: FocusBracketSettings(nearLensPosition: 0.05, farLensPosition: 0.25, density: .standard)
        )
        let hyperfocalSpanPositions = FocusBracketingPlanner.planPositions(
            settings: FocusBracketSettings(nearLensPosition: 0.75, farLensPosition: 0.95, density: .standard)
        )
        XCTAssertGreaterThan(macroSpanPositions.count, hyperfocalSpanPositions.count)
    }

    internal func testPlanPositionsDensityOrderingFineGreaterThanStandardGreaterThanFast() {
        let finePositions = FocusBracketingPlanner.planPositions(
            settings: FocusBracketSettings(nearLensPosition: 0.15, farLensPosition: 0.85, density: .fine)
        )
        let standardPositions = FocusBracketingPlanner.planPositions(
            settings: FocusBracketSettings(nearLensPosition: 0.15, farLensPosition: 0.85, density: .standard)
        )
        let fastPositions = FocusBracketingPlanner.planPositions(
            settings: FocusBracketSettings(nearLensPosition: 0.15, farLensPosition: 0.85, density: .fast)
        )

        XCTAssertGreaterThan(finePositions.count, standardPositions.count)
        XCTAssertGreaterThan(standardPositions.count, fastPositions.count)
    }

    internal func testEstimatedBreathingScaleBehavior() {
        let identical = FocusBracketingPlanner.estimatedBreathingScale(from: 0.45, to: 0.45)
        XCTAssertEqual(identical, 1.0, accuracy: 1e-6)

        let farther = FocusBracketingPlanner.estimatedBreathingScale(from: 0.20, to: 0.85)
        XCTAssertGreaterThan(farther, 1.0)

        let closer = FocusBracketingPlanner.estimatedBreathingScale(from: 0.85, to: 0.20)
        XCTAssertLessThan(closer, 1.0)
    }

    // MARK: - ExposureBracketSettings Tests

    internal func testExposureBracketEVOffsetsSymmetryAndCenterBias() {
        for count in [3, 5, 7] {
            let settings = ExposureBracketSettings(frameCount: count, stepEV: 1.5, delivery: .merge16BitTIFF)
            let offsets = settings.evOffsets()

            XCTAssertEqual(offsets.count, count)
            XCTAssertEqual(offsets[count / 2], 0.0, accuracy: 1e-5)

            for index in 0..<count {
                if index > 0 {
                    XCTAssertEqual(offsets[index] - offsets[index - 1], 1.5, accuracy: 1e-5)
                }
                let mirrorIndex = count - 1 - index
                XCTAssertEqual(offsets[index] + offsets[mirrorIndex], 0.0, accuracy: 1e-5)
            }
        }

        let biasedSettings = ExposureBracketSettings(frameCount: 5, stepEV: 1.0, delivery: .merge16BitTIFF)
        let centerBias: Float = 0.7
        let biasedOffsets = biasedSettings.evOffsets(centerBias: centerBias)
        let expected: [Float] = [-1.3, -0.3, 0.7, 1.7, 2.7]

        XCTAssertEqual(biasedOffsets.count, expected.count)
        for index in 0..<expected.count {
            XCTAssertEqual(biasedOffsets[index], expected[index], accuracy: 1e-5)
            let mirrorIndex = biasedOffsets.count - 1 - index
            XCTAssertEqual(biasedOffsets[index] + biasedOffsets[mirrorIndex], 2.0 * centerBias, accuracy: 1e-5)
        }
    }

    // MARK: - FramelineGuide Tests

    internal func testFramelineGuideNormalizedRect() throws {
        // 35mm inside 24mm physical lens -> centered sub-rect of scale 24 / 35
        let rect35In24 = try XCTUnwrap(FramelineGuide.mm35.normalizedRect(for: .wide24))
        let expectedScale = CGFloat(24.0 / 35.0)
        XCTAssertEqual(rect35In24.width, expectedScale, accuracy: 1e-5)
        XCTAssertEqual(rect35In24.height, expectedScale, accuracy: 1e-5)
        XCTAssertEqual(rect35In24.midX, 0.5, accuracy: 1e-5)
        XCTAssertEqual(rect35In24.midY, 0.5, accuracy: 1e-5)

        // 28mm inside 48mm physical lens -> nil (target focal length is narrower/wider check: 28 <= 48)
        XCTAssertNil(FramelineGuide.mm28.normalizedRect(for: .sensorCrop48))
        XCTAssertNil(FramelineGuide.none.normalizedRect(for: .wide24))

        // XPAN 65:24 -> wide aspect centered rect
        let xpanRect = try XCTUnwrap(FramelineGuide.xpan65x24.normalizedRect(for: .wide24))
        XCTAssertEqual(xpanRect.midX, 0.5, accuracy: 1e-5)
        XCTAssertEqual(xpanRect.midY, 0.5, accuracy: 1e-5)
        XCTAssertGreaterThan(xpanRect.width, xpanRect.height * 2.0)
        XCTAssertEqual(xpanRect.width / xpanRect.height, 0.92 / (24.0 / 65.0), accuracy: 1e-4)
    }

    // MARK: - ElectronicND & ExposureScale Tests

    internal func testElectronicNDStopsAndFactor() {
        XCTAssertEqual(ElectronicND.off.stops, 0)
        XCTAssertEqual(ElectronicND.off.factor, 1)
        XCTAssertEqual(ElectronicND.off.shortBadge, "ND OFF")

        XCTAssertEqual(ElectronicND.nd4.stops, 2)
        XCTAssertEqual(ElectronicND.nd4.factor, 4)

        XCTAssertEqual(ElectronicND.nd16.stops, 4)
        XCTAssertEqual(ElectronicND.nd16.factor, 16)

        XCTAssertEqual(ElectronicND.nd64.stops, 6)
        XCTAssertEqual(ElectronicND.nd64.factor, 64)
        XCTAssertEqual(ElectronicND.nd64.shortBadge, "ND64")

        XCTAssertEqual(ElectronicND.nd1024.stops, 10)
        XCTAssertEqual(ElectronicND.nd1024.factor, 1024)
    }

    internal func testExposureScaleFormatting() {
        XCTAssertEqual(ExposureScale.formatShutter(1.0 / 250.0), "1/250")
        XCTAssertEqual(ExposureScale.formatShutter(2.0), "2\"")
        XCTAssertEqual(ExposureScale.formatShutter(1.5), "1.5\"")
        XCTAssertEqual(ExposureScale.formatISO(100), "ISO 100")
        XCTAssertEqual(ExposureScale.formatEV(1.5), "+1.5 EV")
        XCTAssertEqual(ExposureScale.formatEV(-1.0), "-1.0 EV")
        XCTAssertEqual(ExposureScale.formatEV(0.0), "±0.0 EV")
    }
}
