import Foundation
import Photos

public struct PhotoAssetDescriptor: Equatable, Sendable {
    public let localIdentifier: String
    public let filename: String
    public let isFavorite: Bool
    public let isScreenshot: Bool
    public let isVideo: Bool
    public let isICloudOnly: Bool
    public let createdAt: Date
    public let modifiedAt: Date

    public init(
        localIdentifier: String,
        filename: String,
        isFavorite: Bool = false,
        isScreenshot: Bool = false,
        isVideo: Bool = false,
        isICloudOnly: Bool = false,
        createdAt: Date = Date(),
        modifiedAt: Date = Date()
    ) {
        self.localIdentifier = localIdentifier
        self.filename = filename
        self.isFavorite = isFavorite
        self.isScreenshot = isScreenshot
        self.isVideo = isVideo
        self.isICloudOnly = isICloudOnly
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }
}

/// Protocol boundary so `swift test` runs headless without triggering macOS PhotoKit TCC dialogs.
public protocol PhotoLibraryProvider: Sendable {
    func fetchAssets(allowNetworkAccess: Bool) async throws -> [PhotoAssetDescriptor]
}

public final class SystemPhotoLibraryProvider: PhotoLibraryProvider {
    public init() {}

    public func fetchAssets(allowNetworkAccess: Bool = false) async throws -> [PhotoAssetDescriptor] {
        // Default policy: never download iCloud originals during background indexing.
        _ = allowNetworkAccess
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            return []
        }

        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result = PHAsset.fetchAssets(with: options)

        var items: [PhotoAssetDescriptor] = []
        items.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in
            let resources = PHAssetResource.assetResources(for: asset)
            let filename = resources.first?.originalFilename ?? "\(asset.localIdentifier).jpg"
            let isScreenshot = asset.mediaSubtypes.contains(.photoScreenshot)
            let isICloudOnly = resources.allSatisfy { ($0.value(forKey: "locallyAvailable") as? Bool) == false }
            items.append(
                PhotoAssetDescriptor(
                    localIdentifier: asset.localIdentifier,
                    filename: filename,
                    isFavorite: asset.isFavorite,
                    isScreenshot: isScreenshot,
                    isVideo: asset.mediaType == .video,
                    isICloudOnly: isICloudOnly,
                    createdAt: asset.creationDate ?? Date(),
                    modifiedAt: asset.modificationDate ?? asset.creationDate ?? Date()
                )
            )
        }
        return items
    }
}

public final class MockPhotoLibraryProvider: PhotoLibraryProvider {
    private let assets: [PhotoAssetDescriptor]

    public init(assets: [PhotoAssetDescriptor]) {
        self.assets = assets
    }

    public func fetchAssets(allowNetworkAccess: Bool) async throws -> [PhotoAssetDescriptor] {
        assets
    }
}
