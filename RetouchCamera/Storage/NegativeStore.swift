import CoreGraphics
import Foundation
import ImageIO
import Observation
import Photos
import RetouchImaging
import RetouchModel
import UIKit
import UniformTypeIdentifiers

/// 已采集落盘的一张（或一组）数字底片记录，仅供快门后极速 100% 验片与直通 RetouchStudio
public struct CapturedNegative: Identifiable, Sendable {
    public let id: UUID
    public let fileURL: URL
    public let depthSidecarURL: URL?
    public let sequenceFolderURL: URL?
    public let width: Int
    public let height: Int
    public let bitsPerComponent: Int
    public let formatBadge: String
    public let summary: CaptureMetadataSummary
    public var rating: Int
    public var colorLabel: ColorLabel?

    public init(
        id: UUID = UUID(),
        fileURL: URL,
        depthSidecarURL: URL? = nil,
        sequenceFolderURL: URL? = nil,
        width: Int,
        height: Int,
        bitsPerComponent: Int,
        formatBadge: String,
        summary: CaptureMetadataSummary,
        rating: Int = 0,
        colorLabel: ColorLabel? = nil
    ) {
        self.id = id
        self.fileURL = fileURL
        self.depthSidecarURL = depthSidecarURL
        self.sequenceFolderURL = sequenceFolderURL
        self.width = width
        self.height = height
        self.bitsPerComponent = bitsPerComponent
        self.formatBadge = formatBadge
        self.summary = summary
        self.rating = rating
        self.colorLabel = colorLabel
    }

    public var resolutionMegapixelsText: String {
        let mp = Double(width * height) / 1_000_000.0
        return String(format: "%.1f MP (%d×%d)", mp, width, height)
    }

    public var fileSizeText: String {
        let bytes = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        }
        return String(format: "%d KB", max(bytes / 1024, 1))
    }
}

/// 数字底片存储与 RetouchStudio 目录直连管理
@MainActor
@Observable
public final class NegativeStore {
    private static let folderBookmarkKey: String = "rc.outputFolderBookmark"
    private static let mirrorToPhotosKey: String = "rc.mirrorToPhotos"
    private static let counterKey: String = "rc.shutterCounter"

    public private(set) var outputFolder: URL
    public private(set) var isUsingSharedFolder: Bool = false
    public var mirrorToPhotoLibrary: Bool {
        didSet { defaults.set(mirrorToPhotoLibrary, forKey: Self.mirrorToPhotosKey) }
    }
    public private(set) var recentNegatives: [CapturedNegative] = []
    public var statusBanner: String?

    private let defaults: UserDefaults
    private var scopedFolder: URL?

    public static var defaultNegativesFolder: URL {
        let url = URL.documentsDirectory.appendingPathComponent("底片", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.outputFolder = Self.defaultNegativesFolder
        self.mirrorToPhotoLibrary = defaults.bool(forKey: Self.mirrorToPhotosKey)
        restoreSavedFolder()
        reloadRecentFromDisk()
    }

    public var outputFolderDisplayName: String {
        isUsingSharedFolder ? outputFolder.lastPathComponent : "本机 › 底片"
    }

    /// 选择与 RetouchStudio 共用的文件夹（如「RetouchStudio › 图库」或 iCloud 云盘同步文件夹），实现拍完零导入直修
    @discardableResult
    public func selectSharedFolder(_ url: URL) -> Bool {
        let accessing = url.startAccessingSecurityScopedResource()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            if accessing { url.stopAccessingSecurityScopedResource() }
            statusBanner = "无法访问所选文件夹"
            return false
        }
        releaseScopedFolder()
        if accessing { scopedFolder = url }
        outputFolder = url
        isUsingSharedFolder = url.standardizedFileURL != Self.defaultNegativesFolder.standardizedFileURL
        if let bookmark = try? url.bookmarkData() {
            defaults.set(bookmark, forKey: Self.folderBookmarkKey)
        }
        reloadRecentFromDisk()
        statusBanner = "底片将直接写入「\(url.lastPathComponent)」"
        return true
    }

    public func resetToDefaultFolder() {
        releaseScopedFolder()
        defaults.removeObject(forKey: Self.folderBookmarkKey)
        outputFolder = Self.defaultNegativesFolder
        isUsingSharedFolder = false
        reloadRecentFromDisk()
    }

    /// 保存原始 DNG 数据（单帧 Pure Bayer RAW 或 Apple ProRAW）
    public func saveRawDNG(
        data: Data,
        pixelWidth: Int,
        pixelHeight: Int,
        isProRAW: Bool,
        depthBitmap: TIFFCodec.Bitmap? = nil,
        summary: CaptureMetadataSummary
    ) throws -> CapturedNegative {
        let baseName = nextFileStem(mode: summary.mode)
        let dngURL = outputFolder.appendingPathComponent("\(baseName).dng")
        try data.write(to: dngURL, options: .atomic)

        var depthURL: URL?
        if let depthBitmap {
            let targetDepthURL = outputFolder.appendingPathComponent("\(baseName)_depth.tif")
            try? TIFFCodec.write(depthBitmap, to: targetDepthURL, compress: true)
            depthURL = targetDepthURL
        }

        try CameraMetadataXMP.writeSidecar(for: dngURL, summary: summary)
        if mirrorToPhotoLibrary {
            mirrorFileToPhotos(dngURL)
        }

        let item = CapturedNegative(
            fileURL: dngURL,
            depthSidecarURL: depthURL,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: isProRAW ? 16 : 14,
            formatBadge: isProRAW ? "ProRAW DNG" : "BAYER DNG",
            summary: summary
        )
        recentNegatives.insert(item, at: 0)
        return item
    }

    /// 使用 `RetouchImaging.TIFFCodec` 多核写出 16 位无损 Deflate TIFF 底片（用于长曝光、包围 HDR、对焦堆栈、像素位移超分）
    public func save16BitTIFF(
        bitmap: TIFFCodec.Bitmap,
        depthBitmap: TIFFCodec.Bitmap? = nil,
        sequenceFolderURL: URL? = nil,
        summary: CaptureMetadataSummary
    ) throws -> CapturedNegative {
        let baseName = nextFileStem(mode: summary.mode)
        let tiffURL = outputFolder.appendingPathComponent("\(baseName).tif")
        let exifEntries = TIFFCodec.metadata(fromProperties: Self.makeImageIOProperties(summary: summary, width: bitmap.width, height: bitmap.height))
        try TIFFCodec.write(bitmap, to: tiffURL, metadata: exifEntries, compress: true)

        var depthURL: URL?
        if let depthBitmap {
            let targetDepthURL = outputFolder.appendingPathComponent("\(baseName)_depth.tif")
            try? TIFFCodec.write(depthBitmap, to: targetDepthURL, compress: true)
            depthURL = targetDepthURL
        }

        try CameraMetadataXMP.writeSidecar(for: tiffURL, summary: summary)
        if mirrorToPhotoLibrary {
            mirrorFileToPhotos(tiffURL)
        }

        let item = CapturedNegative(
            fileURL: tiffURL,
            depthSidecarURL: depthURL,
            sequenceFolderURL: sequenceFolderURL,
            width: bitmap.width,
            height: bitmap.height,
            bitsPerComponent: bitmap.bitsPerComponent,
            formatBadge: "16-BIT TIFF",
            summary: summary
        )
        recentNegatives.insert(item, at: 0)
        return item
    }

    /// 创建包围序列子文件夹并写入整组原始帧（供需要保留全套源帧的场景）
    public func saveRawSequenceFolder(
        frames: [(data: Data, ext: String)],
        representativeBitmap: TIFFCodec.Bitmap,
        summary: CaptureMetadataSummary
    ) throws -> CapturedNegative {
        let stem = nextFileStem(mode: summary.mode)
        let seqDir = outputFolder.appendingPathComponent("\(stem)_SEQ", isDirectory: true)
        try FileManager.default.createDirectory(at: seqDir, withIntermediateDirectories: true)

        for (index, frame) in frames.enumerated() {
            let frameURL = seqDir.appendingPathComponent(String(format: "%@_F%02d.%@", stem, index + 1, frame.ext))
            try frame.data.write(to: frameURL, options: .atomic)
        }

        return try save16BitTIFF(
            bitmap: representativeBitmap,
            sequenceFolderURL: seqDir,
            summary: summary
        )
    }

    /// 更新星级（0~5），直接写入 XMP，与 RetouchStudio / Lightroom 同步
    public func updateRating(_ rating: Int, for id: UUID) {
        guard let idx = recentNegatives.firstIndex(where: { $0.id == id }) else { return }
        let clamped = min(max(rating, 0), 5)
        recentNegatives[idx].rating = clamped
        try? PhotoXMP.writeRating(clamped, to: recentNegatives[idx].fileURL)
    }

    /// 更新色标，直接写入 XMP，与 RetouchStudio / Lightroom 同步
    public func updateColorLabel(_ label: ColorLabel?, for id: UUID) {
        guard let idx = recentNegatives.firstIndex(where: { $0.id == id }) else { return }
        recentNegatives[idx].colorLabel = label
        try? PhotoXMP.writeLabel(label, to: recentNegatives[idx].fileURL)
    }

    /// 极速验片发现虚焦/废片时当场删除原片及附属 XMP / Depth
    public func deleteNegative(id: UUID) {
        guard let idx = recentNegatives.firstIndex(where: { $0.id == id }) else { return }
        let item = recentNegatives.remove(at: idx)
        try? FileManager.default.removeItem(at: item.fileURL)
        for sidecar in PhotoXMP.sidecarURLs(for: item.fileURL) {
            try? FileManager.default.removeItem(at: sidecar)
        }
        if let depth = item.depthSidecarURL {
            try? FileManager.default.removeItem(at: depth)
        }
        if let seq = item.sequenceFolderURL {
            try? FileManager.default.removeItem(at: seq)
        }
    }

    // MARK: - Private Helpers

    private func restoreSavedFolder() {
        guard let data = defaults.data(forKey: Self.folderBookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return }
        let accessing = url.startAccessingSecurityScopedResource()
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            if accessing { scopedFolder = url }
            outputFolder = url
            isUsingSharedFolder = url.standardizedFileURL != Self.defaultNegativesFolder.standardizedFileURL
        } else if accessing {
            url.stopAccessingSecurityScopedResource()
        }
    }

    private func releaseScopedFolder() {
        scopedFolder?.stopAccessingSecurityScopedResource()
        scopedFolder = nil
    }

    private func nextFileStem(mode: CaptureMode) -> String {
        let next = defaults.integer(forKey: Self.counterKey) + 1
        defaults.set(next, forKey: Self.counterKey)
        let suffix: String
        switch mode {
        case .single: suffix = "RAW"
        case .longExposure: suffix = "LEXP"
        case .exposureBracket: suffix = "HDR"
        case .focusBracket: suffix = "FSTK"
        case .pixelShift: suffix = "PSFT"
        }
        return String(format: "RC_%04d_%@", next % 10000, suffix)
    }

    private func reloadRecentFromDisk() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: outputFolder,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            recentNegatives = []
            return
        }

        let supportedExts: Set<String> = ["dng", "tif", "tiff"]
        let filtered = urls.filter { url in
            supportedExts.contains(url.pathExtension.lowercased()) && !url.deletingPathExtension().lastPathComponent.hasSuffix("_depth")
        }
        let sorted = filtered.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return da > db
        }

        recentNegatives = sorted.prefix(30).compactMap { url in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
                return nil
            }
            let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
            let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
            let depth = (props[kCGImagePropertyDepth] as? Int) ?? 16
            let marks = PhotoXMP.read(url)
            let isDNG = url.pathExtension.lowercased() == "dng"
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let summary = CaptureMetadataSummary(
                mode: .single,
                lensMM: 24,
                fNumber: 1.78,
                shutterSeconds: 1.0 / 125.0,
                iso: 64,
                kelvin: 5500,
                capturedAt: created
            )
            return CapturedNegative(
                fileURL: url,
                width: w,
                height: h,
                bitsPerComponent: depth,
                formatBadge: isDNG ? "RAW DNG" : "16-BIT TIFF",
                summary: summary,
                rating: marks.rating,
                colorLabel: marks.label
            )
        }
    }

    private func mirrorFileToPhotos(_ fileURL: URL) {
        Task.detached {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else { return }
            try? await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, fileURL: fileURL, options: nil)
            }
        }
    }

    private static func makeImageIOProperties(summary: CaptureMetadataSummary, width: Int, height: Int) -> [CFString: Any] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let dateString = formatter.string(from: summary.capturedAt)

        let exif: [CFString: Any] = [
            kCGImagePropertyExifExposureTime: summary.shutterSeconds,
            kCGImagePropertyExifFNumber: summary.fNumber,
            kCGImagePropertyExifISOSpeedRatings: [Int(summary.iso.rounded())],
            kCGImagePropertyExifFocalLenIn35mmFilm: summary.lensMM,
            kCGImagePropertyExifDateTimeOriginal: dateString,
            kCGImagePropertyExifPixelXDimension: width,
            kCGImagePropertyExifPixelYDimension: height,
            kCGImagePropertyExifUserComment: "RetouchCamera \(summary.mode.shortTag) (\(summary.mergedFrameCount)F)"
        ]
        let tiff: [CFString: Any] = [
            kCGImagePropertyTIFFMake: "Apple",
            kCGImagePropertyTIFFModel: "iPhone (RetouchCamera)",
            kCGImagePropertyTIFFSoftware: "RetouchCamera 0.1 -> RetouchStudio",
            kCGImagePropertyTIFFDateTime: dateString
        ]
        return [
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyTIFFDictionary: tiff
        ]
    }
}
