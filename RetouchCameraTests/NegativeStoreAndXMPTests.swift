import CoreGraphics
import Foundation
import ImageIO
@testable import RetouchCamera
import RetouchImaging
import RetouchModel
import XCTest

@MainActor
internal final class NegativeStoreAndXMPTests: XCTestCase {

    private struct IsolatedStoreContext {
        internal let store: NegativeStore
        internal let tempDirectory: URL
        internal let defaults: UserDefaults
        internal let suiteName: String

        internal init(
            store: NegativeStore,
            tempDirectory: URL,
            defaults: UserDefaults,
            suiteName: String
        ) {
            self.store = store
            self.tempDirectory = tempDirectory
            self.defaults = defaults
            self.suiteName = suiteName
        }
    }

    // MARK: - 16-bit TIFF + Depth Sidecar + ImageLoader / TIFFCodec Verification

    internal func testSave16BitTIFFWithDepthCreatesSidecarsAndReadsBack16BitDimensions() throws {
        let context = try makeIsolatedContext()
        defer { cleanupIsolatedContext(context) }

        let mainBitmap = try make16BitGradientBitmap(width: 80, height: 60)
        let depthBitmap = try make16BitGradientBitmap(width: 40, height: 30)
        let summary = CaptureMetadataSummary(
            mode: .exposureBracket,
            lensMM: 24,
            fNumber: 1.78,
            virtualFStop: 5.6,
            electronicNDStops: 6,
            shutterSeconds: 1.0 / 125.0,
            iso: 64,
            kelvin: 5600,
            tint: 4,
            mergedFrameCount: 5,
            frameline: .mm35,
            pitchDegrees: 1.2,
            rollDegrees: -0.4
        )

        let negative = try context.store.save16BitTIFF(
            bitmap: mainBitmap,
            depthBitmap: depthBitmap,
            summary: summary
        )

        XCTAssertEqual(negative.width, 80)
        XCTAssertEqual(negative.height, 60)
        XCTAssertEqual(negative.bitsPerComponent, 16)
        XCTAssertTrue(FileManager.default.fileExists(atPath: negative.fileURL.path))
        XCTAssertEqual(negative.fileURL.pathExtension.lowercased(), "tif")

        let depthURL = try XCTUnwrap(negative.depthSidecarURL)
        XCTAssertTrue(depthURL.lastPathComponent.hasSuffix("_depth.tif"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: depthURL.path))

        let xmpURL = PhotoXMP.sidecarURLs(for: negative.fileURL)[0]
        XCTAssertTrue(FileManager.default.fileExists(atPath: xmpURL.path))

        // Verify TIFFCodec 16-bit decode accuracy
        let decoded = try XCTUnwrap(TIFFCodec.decode(negative.fileURL))
        XCTAssertEqual(decoded.image.width, 80)
        XCTAssertEqual(decoded.image.height, 60)
        XCTAssertEqual(decoded.image.bitsPerComponent, 16)

        // Verify CGImageSource reports 16-bit depth and exact dimensions
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithURL(negative.fileURL as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 80)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 60)
        XCTAssertEqual(props[kCGImagePropertyDepth] as? Int, 16)

        // Verify RetouchImaging.ImageLoader loads the 16-bit TIFF cleanly
        let loaded = try ImageLoader.load(negative.fileURL)
        XCTAssertEqual(Int(loaded.full.extent.width), 80)
        XCTAssertEqual(Int(loaded.full.extent.height), 60)
    }

    // MARK: - CameraMetadataXMP & RetouchModel.PhotoXMP Round-Trip

    internal func testCameraMetadataXMPAndRatingColorLabelRoundTripViaPhotoXMP() throws {
        let context = try makeIsolatedContext()
        defer { cleanupIsolatedContext(context) }

        let bitmap = try make16BitGradientBitmap(width: 48, height: 36)
        let summary = CaptureMetadataSummary(
            mode: .focusBracket,
            lensMM: 48,
            fNumber: 1.78,
            virtualFStop: 8.0,
            electronicNDStops: 4,
            shutterSeconds: 1.0 / 60.0,
            iso: 100,
            kelvin: 5200,
            tint: -3,
            mergedFrameCount: 9,
            frameline: .xpan65x24
        )

        let negative = try context.store.save16BitTIFF(bitmap: bitmap, summary: summary)
        let sidecarURL = PhotoXMP.sidecarURLs(for: negative.fileURL)[0]
        let initialXML = try String(contentsOf: sidecarURL, encoding: .utf8)

        XCTAssertEqual(PhotoXMP.property("rc:CaptureMode", inXMP: initialXML), CaptureMode.focusBracket.shortTag)
        XCTAssertEqual(PhotoXMP.property("rc:MergedFrames", inXMP: initialXML), "9")
        XCTAssertEqual(PhotoXMP.property("rc:FocalLength35mm", inXMP: initialXML), "48")

        // Round-trip rating & color label updates through NegativeStore -> PhotoXMP.read
        context.store.updateRating(4, for: negative.id)
        context.store.updateColorLabel(.green, for: negative.id)

        XCTAssertEqual(context.store.recentNegatives.first?.rating, 4)
        XCTAssertEqual(context.store.recentNegatives.first?.colorLabel, .green)

        let marks = PhotoXMP.read(negative.fileURL)
        XCTAssertEqual(marks.rating, 4)
        XCTAssertEqual(marks.label, .green)

        // Ensure RetouchCamera custom rc:* metadata remained intact after PhotoXMP updates
        let updatedXML = try String(contentsOf: sidecarURL, encoding: .utf8)
        XCTAssertEqual(PhotoXMP.property("rc:CaptureMode", inXMP: updatedXML), CaptureMode.focusBracket.shortTag)
        XCTAssertEqual(PhotoXMP.property("rc:MergedFrames", inXMP: updatedXML), "9")
        XCTAssertEqual(PhotoXMP.property("rc:FocalLength35mm", inXMP: updatedXML), "48")
    }

    // MARK: - Raw Sequence Subfolder & Full Cleanup on Delete

    internal func testSaveRawSequenceFolderAndDeleteNegativeRemovesAllAssociatedFiles() throws {
        let context = try makeIsolatedContext()
        defer { cleanupIsolatedContext(context) }

        let representative = try make16BitGradientBitmap(width: 32, height: 24)
        let depth = try make16BitGradientBitmap(width: 16, height: 12)
        let rawFrames: [(data: Data, ext: String)] = [
            (Data("RAW_FRAME_01".utf8), "dng"),
            (Data("RAW_FRAME_02".utf8), "dng"),
            (Data("RAW_FRAME_03".utf8), "dng")
        ]
        let summary = CaptureMetadataSummary(
            mode: .exposureBracket,
            lensMM: 24,
            fNumber: 1.78,
            shutterSeconds: 1.0 / 250.0,
            iso: 80,
            kelvin: 5500,
            mergedFrameCount: 3
        )

        // 1. Verify saveRawSequenceFolder writes _SEQ directory containing all raw frames
        let seqNegative = try context.store.saveRawSequenceFolder(
            frames: rawFrames,
            representativeBitmap: representative,
            summary: summary
        )

        let seqFolderURL = try XCTUnwrap(seqNegative.sequenceFolderURL)
        XCTAssertTrue(seqFolderURL.lastPathComponent.hasSuffix("_SEQ"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: seqFolderURL.path))

        let seqContents = try FileManager.default.contentsOfDirectory(
            at: seqFolderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }

        XCTAssertEqual(seqContents.count, 3)
        XCTAssertEqual(try Data(contentsOf: seqContents[0]), Data("RAW_FRAME_01".utf8))
        XCTAssertEqual(try Data(contentsOf: seqContents[1]), Data("RAW_FRAME_02".utf8))
        XCTAssertEqual(try Data(contentsOf: seqContents[2]), Data("RAW_FRAME_03".utf8))

        let seqMainURL = seqNegative.fileURL
        let seqXMPURL = PhotoXMP.sidecarURLs(for: seqMainURL)[0]
        XCTAssertTrue(FileManager.default.fileExists(atPath: seqMainURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: seqXMPURL.path))

        context.store.deleteNegative(id: seqNegative.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: seqMainURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: seqXMPURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: seqFolderURL.path))

        // 2. Also verify deleteNegative removes depth sidecar + main file + XMP + sequence folder together
        let extraSeqDir = context.tempDirectory.appendingPathComponent("CUSTOM_SEQ", isDirectory: true)
        try FileManager.default.createDirectory(at: extraSeqDir, withIntermediateDirectories: true)
        try Data("FRAME".utf8).write(to: extraSeqDir.appendingPathComponent("F01.dng"))

        let fullNegative = try context.store.save16BitTIFF(
            bitmap: representative,
            depthBitmap: depth,
            sequenceFolderURL: extraSeqDir,
            summary: summary
        )
        let fullMainURL = fullNegative.fileURL
        let fullXMPURL = PhotoXMP.sidecarURLs(for: fullMainURL)[0]
        let fullDepthURL = try XCTUnwrap(fullNegative.depthSidecarURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: fullMainURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fullXMPURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fullDepthURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extraSeqDir.path))

        context.store.deleteNegative(id: fullNegative.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fullMainURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fullXMPURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fullDepthURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: extraSeqDir.path))
        XCTAssertFalse(context.store.recentNegatives.contains(where: { $0.id == fullNegative.id }))
    }

    // MARK: - Private Helpers

    private func makeIsolatedContext() throws -> IsolatedStoreContext {
        let suiteName = "com.moatable.RetouchCameraTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetouchCameraTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let store = NegativeStore(defaults: defaults)
        store.mirrorToPhotoLibrary = false
        XCTAssertTrue(store.selectSharedFolder(tempDir))
        XCTAssertEqual(store.outputFolder.standardizedFileURL, tempDir.standardizedFileURL)

        return IsolatedStoreContext(
            store: store,
            tempDirectory: tempDir,
            defaults: defaults,
            suiteName: suiteName
        )
    }

    private func cleanupIsolatedContext(_ context: IsolatedStoreContext) {
        try? FileManager.default.removeItem(at: context.tempDirectory)
        context.defaults.removePersistentDomain(forName: context.suiteName)
    }

    private func make16BitGradientBitmap(width: Int, height: Int) throws -> TIFFCodec.Bitmap {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmap = try XCTUnwrap(
            TIFFCodec.Bitmap(
                width: width,
                height: height,
                bitsPerComponent: 16,
                hasAlpha: false,
                space: space
            )
        )
        for y in 0..<height {
            let rowPtr = (bitmap.data.mutableBytes + y * bitmap.bytesPerRow).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width {
                let r = UInt16((x * 65535) / max(width - 1, 1))
                let g = UInt16((y * 65535) / max(height - 1, 1))
                let b = UInt16(((x + y) * 65535) / max(width + height - 2, 1))
                rowPtr[x * 4] = r.littleEndian
                rowPtr[x * 4 + 1] = g.littleEndian
                rowPtr[x * 4 + 2] = b.littleEndian
                rowPtr[x * 4 + 3] = UInt16.max.littleEndian
            }
        }
        return bitmap
    }
}
