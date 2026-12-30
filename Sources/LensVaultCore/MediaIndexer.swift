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
                   abs(existing.modifiedAt.timeIntervalSince(modifiedAt)) < 1.0 {
                    skipped += 1
                    continue
                }

                var ocrText = ""
                var hasFaces = false
                var featurePrintData: Data?
                if isImage && enableVision {
                    if let analysis = try? VisionAnalyzer.analyzeImage(at: fileURL) {
                        ocrText = analysis.ocrText
                        hasFaces = analysis.hasFaces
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

    public func syncPhotoLibrary(
        provider: PhotoLibraryProvider,
        allowNetworkAccess: Bool = false
    ) async throws -> PhotoSyncSummary {
        let assets = try await provider.fetchAssets(allowNetworkAccess: allowNetworkAccess)
        var synced = 0
        var ocrProcessed = 0

        for asset in assets {
            let itemID = "pk:\(asset.localIdentifier)"
            let existing = try store.fetchItem(id: itemID)

            var ocrText = existing?.ocrText ?? ""
            var hasFaces = existing?.hasFaces ?? false
            var featurePrintData: Data?
            let alreadyHasFeaturePrint = (try? store.hasFeaturePrint(id: itemID)) ?? false

            if enableVision && !asset.isVideo && (ocrText.isEmpty || !alreadyHasFeaturePrint) {
                if let cgImage = provider.loadLocalCGImage(localIdentifier: asset.localIdentifier, maxDimension: 1024),
                   let analysis = try? VisionAnalyzer.analyzeCGImage(cgImage) {
                    if ocrText.isEmpty {
                        ocrText = analysis.ocrText
                        hasFaces = analysis.hasFaces
                        ocrProcessed += 1
                    }
                    featurePrintData = analysis.featurePrintData
                }
            }

            let item = MediaItem(
                id: itemID,
                sourceType: .photokit,
                phAssetLocalIdentifier: asset.localIdentifier,
                filePath: nil,
                filename: asset.filename,
                fileSize: existing?.fileSize ?? 0,
                sha256: existing?.sha256,
                isICloudOnly: asset.isICloudOnly,
                hasFaces: hasFaces,
                isFavorite: asset.isFavorite,
                isScreenshot: asset.isScreenshot,
                isVideo: asset.isVideo,
                isHidden: existing?.isHidden ?? false,
                ocrText: ocrText,
                transcriptText: existing?.transcriptText ?? "",
                latitude: asset.latitude ?? existing?.latitude,
                longitude: asset.longitude ?? existing?.longitude,
                createdAt: asset.createdAt,
                modifiedAt: asset.modifiedAt
            )
            try store.upsert(item)
            if let featurePrintData {
                try? store.upsertFeaturePrint(id: itemID, data: featurePrintData)
            }
            synced += 1
        }
        return PhotoSyncSummary(syncedCount: synced, ocrProcessedCount: ocrProcessed)
    }
}
