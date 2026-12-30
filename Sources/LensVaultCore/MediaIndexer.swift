import Foundation

public struct IndexSummary: Equatable, Sendable {
    public let scannedCount: Int
    public let indexedCount: Int
    public let skippedCount: Int
    public let errorCount: Int

    public init(scannedCount: Int, indexedCount: Int, skippedCount: Int, errorCount: Int) {
        self.scannedCount = scannedCount
        self.indexedCount = indexedCount
        self.skippedCount = skippedCount
        self.errorCount = errorCount
    }
}

public struct PhotoSyncSummary: Equatable, Sendable {
    public let syncedCount: Int
    public let ocrProcessedCount: Int

    public init(syncedCount: Int, ocrProcessedCount: Int) {
        self.syncedCount = syncedCount
        self.ocrProcessedCount = ocrProcessedCount
    }
}

public final class MediaIndexer {
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "tif", "tiff", "gif"
    ]
    private static let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v"
    ]

    private let store: DatabaseStore
    private let enableVision: Bool

    public init(store: DatabaseStore, enableVision: Bool = true) {
        self.store = store
        self.enableVision = enableVision
    }

    public func indexFolder(at folderURL: URL) -> IndexSummary {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return IndexSummary(scannedCount: 0, indexedCount: 0, skippedCount: 0, errorCount: 1)
        }

        var scanned = 0
        var indexed = 0
        var skipped = 0
        var errors = 0

        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            let isImage = Self.imageExtensions.contains(ext)
            let isVideo = Self.videoExtensions.contains(ext)
            guard isImage || isVideo else { continue }

            scanned += 1
            do {
                let values = try fileURL.resourceValues(forKeys: [
                    .isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey
                ])
                guard values.isRegularFile == true else {
                    skipped += 1
                    continue
                }

                let fileSize = Int64(values.fileSize ?? 0)
                let modifiedAt = values.contentModificationDate ?? Date()
                let createdAt = values.creationDate ?? modifiedAt
                let itemID = "fs:\(fileURL.path)"

                let existing = try store.fetchItem(id: itemID)
                if let existing,
                   existing.fileSize == fileSize,
                   abs(existing.modifiedAt.timeIntervalSince(modifiedAt)) < 1.0,
                   (!enableVision || !isImage || !existing.visualTags.isEmpty) {
                    skipped += 1
                    continue
                }

                var ocrText = existing?.ocrText ?? ""
                var hasFaces = existing?.hasFaces ?? false
                var visualTags = existing?.visualTags ?? ""
                var featurePrintData: Data?
                if isImage && enableVision {
                    if let analysis = try? VisionAnalyzer.analyzeImage(at: fileURL) {
                        ocrText = analysis.ocrText
                        hasFaces = analysis.hasFaces
                        visualTags = analysis.visualTags
                        featurePrintData = analysis.featurePrintData
                    }
                }

                let coord = isImage ? LocationMetadataExtractor.extractCoordinates(from: fileURL) : nil
                let sha256 = try? DuplicateFinder.sha256Hex(for: fileURL)
                let filename = fileURL.lastPathComponent
                let lowerName = filename.lowercased()
                let isScreenshot = lowerName.contains("screenshot")
                    || lowerName.contains("screen shot")
                    || lowerName.contains("cleanshot")

                let item = MediaItem(
                    id: itemID,
                    sourceType: .filesystem,
                    phAssetLocalIdentifier: nil,
                    filePath: fileURL.path,
                    filename: filename,
                    fileSize: fileSize,
                    sha256: sha256,
                    isICloudOnly: false,
                    hasFaces: hasFaces,
                    isFavorite: existing?.isFavorite ?? false,
                    isScreenshot: isScreenshot,
                    isVideo: isVideo,
                    isHidden: existing?.isHidden ?? false,
                    ocrText: ocrText,
                    transcriptText: existing?.transcriptText ?? "",
                    visualTags: visualTags,
                    latitude: coord?.latitude ?? existing?.latitude,
                    longitude: coord?.longitude ?? existing?.longitude,
                    createdAt: createdAt,
                    modifiedAt: modifiedAt
                )
                try store.upsert(item)
                if let featurePrintData {
                    try? store.upsertFeaturePrint(id: itemID, data: featurePrintData)
                }
                indexed += 1
            } catch {
                errors += 1
            }
        }

        return IndexSummary(
            scannedCount: scanned,
            indexedCount: indexed,
            skippedCount: skipped,
            errorCount: errors
        )
    }

    /// Two-phase Apple Photos sync:
    /// Phase 1 upserts all asset metadata + GPS immediately (< 0.2s) and calls `onMetadataSynced`.
    /// Phase 2 runs Vision OCR, 1,300+ scene/object tags, and perceptual feature prints locally with live progress.
    public func syncPhotoLibrary(
        provider: PhotoLibraryProvider,
        allowNetworkAccess: Bool = false,
        onMetadataSynced: ((Int) -> Void)? = nil,
        onVisionProgress: ((Int, Int) -> Void)? = nil
    ) async throws -> PhotoSyncSummary {
        let assets = try await provider.fetchAssets(allowNetworkAccess: allowNetworkAccess)
        var synced = 0
        var visionQueue: [PhotoAssetDescriptor] = []

        for asset in assets {
            let itemID = "pk:\(asset.localIdentifier)"
            let existing = try store.fetchItem(id: itemID)
            let item = MediaItem(
                id: itemID,
                sourceType: .photokit,
                phAssetLocalIdentifier: asset.localIdentifier,
                filePath: nil,
                filename: asset.filename,
                fileSize: existing?.fileSize ?? 0,
                sha256: existing?.sha256,
                isICloudOnly: asset.isICloudOnly,
                hasFaces: existing?.hasFaces ?? false,
                isFavorite: asset.isFavorite,
                isScreenshot: asset.isScreenshot,
                isVideo: asset.isVideo,
                isHidden: existing?.isHidden ?? false,
                ocrText: existing?.ocrText ?? "",
                transcriptText: existing?.transcriptText ?? "",
                visualTags: existing?.visualTags ?? "",
                latitude: asset.latitude ?? existing?.latitude,
                longitude: asset.longitude ?? existing?.longitude,
                createdAt: asset.createdAt,
                modifiedAt: asset.modifiedAt
            )
            try store.upsert(item)
            synced += 1

            if enableVision && !asset.isVideo {
                let alreadyHasFP = (try? store.hasFeaturePrint(id: itemID)) ?? false
                if item.visualTags.isEmpty || !alreadyHasFP {
                    visionQueue.append(asset)
                }
            }
        }

        onMetadataSynced?(synced)

        var ocrProcessed = 0
        let totalToAnalyze = visionQueue.count
        for (index, asset) in visionQueue.enumerated() {
            let itemID = "pk:\(asset.localIdentifier)"
            guard let existing = try store.fetchItem(id: itemID) else { continue }
            if let cgImage = provider.loadLocalCGImage(localIdentifier: asset.localIdentifier, maxDimension: 768),
               let analysis = try? VisionAnalyzer.analyzeCGImage(cgImage) {
                let updated = MediaItem(
                    id: existing.id,
                    sourceType: existing.sourceType,
                    phAssetLocalIdentifier: existing.phAssetLocalIdentifier,
                    filePath: existing.filePath,
                    filename: existing.filename,
                    fileSize: existing.fileSize,
                    sha256: existing.sha256,
                    isICloudOnly: existing.isICloudOnly,
                    hasFaces: analysis.hasFaces || existing.hasFaces,
                    isFavorite: existing.isFavorite,
                    isScreenshot: existing.isScreenshot,
                    isVideo: existing.isVideo,
                    isHidden: existing.isHidden,
                    ocrText: existing.ocrText.isEmpty ? analysis.ocrText : existing.ocrText,
                    transcriptText: existing.transcriptText,
                    visualTags: analysis.visualTags.isEmpty ? existing.visualTags : analysis.visualTags,
                    latitude: existing.latitude,
                    longitude: existing.longitude,
                    createdAt: existing.createdAt,
                    modifiedAt: existing.modifiedAt
                )
                try store.upsert(updated)
                if let fp = analysis.featurePrintData {
                    try? store.upsertFeaturePrint(id: itemID, data: fp)
                }
                ocrProcessed += 1
            }
            if (index + 1) % 5 == 0 || (index + 1) == totalToAnalyze {
                onVisionProgress?(index + 1, totalToAnalyze)
            }
        }

        return PhotoSyncSummary(syncedCount: synced, ocrProcessedCount: ocrProcessed)
    }
}
