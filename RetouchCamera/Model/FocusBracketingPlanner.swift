import Foundation

/// 对焦包围（Focus Bracketing）非线性光学步进规划器
///
/// iOS `AVCaptureDevice` 的 `lensPosition` (0.0 = 最近微距端, 1.0 = 无穷远) 与物理对焦距离呈倒数/超焦距非线性关系：
/// - 近焦端（0.0 ~ 0.35）景深极浅（毫米级），微小 lensPosition 变化就会产生景深断层，必须高密度小步长采样；
/// - 中远焦端（0.65 ~ 1.0）接近超焦距，景深迅速扩大，步长可平滑放宽，避免冗余无效帧。
public enum FocusBracketingPlanner {
    public static let minFrames: Int = 2
    public static let maxFrames: Int = 24

    /// 根据起止焦点与重叠密度生成严格递增（从近点到远点）的 `lensPosition` 序列
    public static func planPositions(settings: FocusBracketSettings) -> [Float] {
        let low = min(max(min(settings.nearLensPosition, settings.farLensPosition), 0), 1)
        let high = min(max(max(settings.nearLensPosition, settings.farLensPosition), 0), 1)

        if high - low < 0.015 {
            return [low, min(low + 0.02, 1.0)]
        }

        var positions: [Float] = [low]
        var current = low

        while current < high && positions.count < maxFrames {
            let localStep = adaptiveDelta(at: current, density: settings.density)
            let next = current + localStep
            if next >= high - localStep * 0.35 || positions.count == maxFrames - 1 {
                positions.append(high)
                break
            }
            positions.append(next)
            current = next
        }

        if let last = positions.last, abs(last - high) > 0.0005 {
            if positions.count >= maxFrames {
                positions[positions.count - 1] = high
            } else {
                positions.append(high)
            }
        }

        return positions
    }

    /// 估算镜头从 `referencePos` 推焦到 `targetPos` 时的呼吸效应缩放补偿系数
    /// 近焦端视野通常略窄（放大率稍大），远焦端视野略宽；对齐时将各帧按此先验加特征微调对齐到首帧
    public static func estimatedBreathingScale(
        from referencePosition: Float,
        to targetPosition: Float,
        maxBreathingRatio: Float = 0.038
    ) -> Float {
        let delta = targetPosition - referencePosition
        // target 比 reference 更远（delta > 0）时画面覆盖更广、物体显小，因此需轻微放大 (> 1.0) 对齐近端首帧
        return 1.0 + delta * maxBreathingRatio
    }

    /// 单步自适应增量：近端（position=0）基础步长约 0.028，远端（position=1）平滑扩展到约 0.115
    private static func adaptiveDelta(at position: Float, density: FocusStepDensity) -> Float {
        let clamped = min(max(position, 0), 1)
        let baseNear: Float = 0.028
        let nonLinearGrowth: Float = 0.088 * pow(clamped, 1.35)
        return max((baseNear + nonLinearGrowth) * density.stepScale, 0.012)
    }
}
