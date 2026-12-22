import CoreMotion
import Foundation
import Observation
import simd

/// 陀螺仪与重力姿态监控：驱动双轴电子水平仪、俯拍十字准星、陀螺仪稳态快门触发与亚像素位移先验
@MainActor
@Observable
public final class MotionMonitor {
    /// 陀螺仪角速度低于该阈值（度/秒）且维持 220ms 视为完全稳态可开拍
    public static let stabilityThresholdDPS: Double = 0.55
    /// 陀螺仪角速度低于该阈值（度/秒）且持续 >= 1.0s 视为架设在三脚架/稳固支撑上
    public static let tripodThresholdDPS: Double = 0.12

    public private(set) var rollDegrees: Double = 0
    public private(set) var pitchDegrees: Double = 0
    public private(set) var angularSpeedDPS: Double = 0.18
    public private(set) var isGyroStable: Bool = true
    public private(set) var isTripodMounted: Bool = false
    public private(set) var isFlatLayOverhead: Bool = false
    public private(set) var iconRotationDegrees: Double = 0

    private let manager: CMMotionManager = CMMotionManager()
    private var stableSince: Date?
    private var tripodSince: Date?
    private var latestRotationRate: SIMD2<Float> = .zero
    private var burstPeakDPS: Double = 0

    public init() {}

    /// 手持安全快门上限（秒）：按 1/(2×等效焦距) 与 1/30s 两者取更快者，避免手持糊片
    public static func safeHandheldShutterSeconds(for lens: OpticalLens) -> Double {
        min(1.0 / Double(max(lens.focalLengthMM * 2, 30)), 1.0 / 30.0)
    }

    public var isLevelLocked: Bool {
        abs(rollDegrees) <= 0.6
    }

    /// 重置单帧/连拍曝光窗口内的峰值角速度追踪器
    public func resetBurstPeak() {
        burstPeakDPS = 0
    }

    /// 读取并清空当前曝光窗口内记录到的峰值角速度（度/秒），供多帧剔抖打标
    public func consumeBurstPeakDPS() -> Double {
        let peak = max(burstPeakDPS, angularSpeedDPS)
        burstPeakDPS = 0
        return peak
    }

    public func start() {
        guard manager.isDeviceMotionAvailable else {
            rollDegrees = 0.0
            pitchDegrees = 0.5
            angularSpeedDPS = 0.15
            isGyroStable = true
            isTripodMounted = false
            tripodSince = nil
            burstPeakDPS = 0
            isFlatLayOverhead = false
            iconRotationDegrees = 0
            return
        }
        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.consume(motion: motion)
        }
    }

    public func stop() {
        manager.stopDeviceMotionUpdates()
    }

    /// 估算两帧曝光间隔（dt 秒）内由机身微旋引起的等效像素偏移先验
    public func samplePixelShiftPrior(dtSeconds: Float = 0.05, focalPixels: Float = 2400) -> SIMD2<Float> {
        SIMD2<Float>(
            latestRotationRate.y * dtSeconds * focalPixels,
            latestRotationRate.x * dtSeconds * focalPixels
        )
    }

    /// 等待机身进入陀螺仪稳态（超时兜底防止手持一直无法触发）
    public func waitForStability(timeoutSeconds: Double = 2.8) async -> Bool {
        if isGyroStable { return true }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if isGyroStable { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return false
    }

    private func consume(motion: CMDeviceMotion) {
        let g = motion.gravity
        // 竖屏握持时：atan2(gx, -gy) 为水平滚转角
        let rollRad = atan2(g.x, -g.y)
        rollDegrees = rollRad * 180.0 / .pi
        pitchDegrees = asin(min(max(g.z, -1.0), 1.0)) * 180.0 / .pi
        isFlatLayOverhead = abs(g.z) > 0.92

        if !isFlatLayOverhead {
            let nextRotation: Double?
            if g.x <= -0.72 {
                nextRotation = 90
            } else if g.x >= 0.72 {
                nextRotation = -90
            } else if abs(g.x) < 0.45 && g.y < -0.55 {
                nextRotation = 0
            } else {
                nextRotation = nil
            }
            if let nextRotation, iconRotationDegrees != nextRotation {
                iconRotationDegrees = nextRotation
            }
        }

        let r = motion.rotationRate
        latestRotationRate = SIMD2<Float>(Float(r.x), Float(r.y))
        let omegaRad = sqrt(r.x * r.x + r.y * r.y + r.z * r.z)
        let dps = omegaRad * 180.0 / .pi
        angularSpeedDPS = dps
        if dps > burstPeakDPS {
            burstPeakDPS = dps
        }

        let now = Date()
        if dps <= Self.stabilityThresholdDPS {
            if let since = stableSince {
                isGyroStable = now.timeIntervalSince(since) >= 0.22
            } else {
                stableSince = now
            }
        } else {
            stableSince = nil
            isGyroStable = false
        }

        // 三脚架 vs 手持自动检测（带迟滞防抖动）：<= 0.12°/s 持续 >= 1.0s 判为三脚架；> 0.216°/s 立即恢复手持
        if dps <= Self.tripodThresholdDPS {
            if let since = tripodSince {
                if now.timeIntervalSince(since) >= 1.0 {
                    isTripodMounted = true
                }
            } else {
                tripodSince = now
            }
        } else if dps > Self.tripodThresholdDPS * 1.8 {
            tripodSince = nil
            isTripodMounted = false
        } else if !isTripodMounted {
            tripodSince = nil
        }
    }
}
