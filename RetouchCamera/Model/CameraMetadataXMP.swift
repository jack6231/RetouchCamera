import Foundation
import RetouchModel

/// 拍摄元数据 XMP 附属文件写入（与 RetouchStudio / Lightroom 100% 兼容）
/// 使用 `RetouchModel.PhotoXMP` 无损更新属性，记录拍摄模式、堆栈帧数、焦段、参考框线与星级/色标。
public struct CaptureMetadataSummary: Equatable, Sendable, Codable {
    public var mode: CaptureMode
    public var lensMM: Int
    public var fNumber: Float
    public var virtualFStop: Float?
    public var electronicNDStops: Int
    public var shutterSeconds: Double
    public var iso: Float
    public var kelvin: Int
    public var tint: Int
    public var mergedFrameCount: Int
    public var frameline: FramelineGuide
    public var pitchDegrees: Double
    public var rollDegrees: Double
    public var capturedAt: Date

    public init(
        mode: CaptureMode,
        lensMM: Int,
        fNumber: Float,
        virtualFStop: Float? = nil,
        electronicNDStops: Int = 0,
        shutterSeconds: Double,
        iso: Float,
        kelvin: Int,
        tint: Int = 0,
        mergedFrameCount: Int = 1,
        frameline: FramelineGuide = .none,
        pitchDegrees: Double = 0,
        rollDegrees: Double = 0,
        capturedAt: Date = Date()
    ) {
        self.mode = mode
        self.lensMM = lensMM
        self.fNumber = fNumber
        self.virtualFStop = virtualFStop
        self.electronicNDStops = electronicNDStops
        self.shutterSeconds = shutterSeconds
        self.iso = iso
        self.kelvin = kelvin
        self.tint = tint
        self.mergedFrameCount = mergedFrameCount
        self.frameline = frameline
        self.pitchDegrees = pitchDegrees
        self.rollDegrees = rollDegrees
        self.capturedAt = capturedAt
    }
}

public enum CameraMetadataXMP {
    private static let rcNamespace = "http://moatable.com/retouchcamera/1.0/"

    /// 为数字底片生成或更新 `.xmp` 附属文件，供 RetouchStudio 与 Lightroom 直接读取筛选
    public static func writeSidecar(
        for photoURL: URL,
        summary: CaptureMetadataSummary,
        rating: Int = 0,
        label: ColorLabel? = nil
    ) throws {
        let sidecarURL = PhotoXMP.sidecarURLs(for: photoURL)[0]
        var props: [String: String] = [
            "xmp:CreatorTool": "RetouchCamera 0.1",
            "rc:CaptureMode": summary.mode.shortTag,
            "rc:FocalLength35mm": "\(summary.lensMM)",
            "rc:PhysicalFNumber": String(format: "%.2f", summary.fNumber),
            "rc:ShutterSeconds": String(format: "%.6f", summary.shutterSeconds),
            "rc:ISO": "\(Int(summary.iso.rounded()))",
            "rc:WhiteBalanceKelvin": "\(summary.kelvin)",
            "rc:WhiteBalanceTint": "\(summary.tint)",
            "rc:MergedFrames": "\(summary.mergedFrameCount)",
            "rc:HorizonRollDeg": String(format: "%.2f", summary.rollDegrees),
            "rc:HorizonPitchDeg": String(format: "%.2f", summary.pitchDegrees)
        ]
        if summary.electronicNDStops > 0 {
            props["rc:ElectronicNDStops"] = "\(summary.electronicNDStops)"
        }
        if let vf = summary.virtualFStop {
            props["rc:TargetVirtualFStop"] = String(format: "%.1f", vf)
        }
        if summary.frameline != .none {
            props["rc:FramelineGuide"] = summary.frameline.rawValue
        }
        if rating > 0 {
            props["xmp:Rating"] = "\(min(max(rating, 0), 5))"
        }
        if let label {
            props["xmp:Label"] = label.xmpValue
        }

        var xml = (try? String(contentsOf: sidecarURL, encoding: .utf8)) ?? baseSidecar()
        for (key, value) in props.sorted(by: { $0.key < $1.key }) {
            xml = PhotoXMP.updating(xml, property: key, value: value)
        }
        try xml.write(to: sidecarURL, atomically: true, encoding: .utf8)
    }

    private static func baseSidecar() -> String {
        """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="RetouchCamera">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:rc="\(rcNamespace)"/>
         </rdf:RDF>
        </x:xmpmeta>

        """
    }
}
