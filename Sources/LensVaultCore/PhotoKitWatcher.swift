import AppKit
import CoreGraphics
import CoreLocation
import Foundation
import Photos

public struct PhotoAssetDescriptor: Equatable, Sendable {
    public let localIdentifier: String
    public let filename: String
    public let isFavorite: Bool
    public let isScreenshot: Bool
    public let isVideo: Bool
    public let isICloudOnly: Bool
    public let latitude: Double?
    public let longitude: Double?
    public let createdAt: Date
    public let modifiedAt: Date

    public init(
        localIdentifier: String,
        filename: String,
        isFavorite: Bool = false,
        isScreenshot: Bool = false,
        isVideo: Bool = false,
        isICloudOnly: Bool = false,
        latitude: Double? = nil,
        longitude: Double? = nil,
        createdAt: Date = Date(),
        modifiedAt: Date = Date()
    ) {
        self.localIdentifier = localIdentifier
        self.filename = filename
        self.isFavorite = isFavorite
        self.isScreenshot = isScreenshot
        self.isVideo = isVideo
        self.isICloudOnly = isICloudOnly
        self.latitude = latitude
        self.longitude = longitude
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }
}

/// Protocol boundary so `swift test` runs headless without triggering macOS PhotoKit TCC dialogs.
public protocol PhotoLibraryProvider: Sendable {
    func fetchAssets(allowNetworkAccess: Bool) async throws -> [PhotoAssetDescriptor]
    func loadLocalCGImage(localIdentifier: String, maxDimension: CGFloat) -> CGImage?
}

public extension PhotoLibraryProvider {
    func loadLocalCGImage(localIdentifier: String, maxDimension: CGFloat) -> CGImage? {
        nil
    }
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
            let coord = asset.location?.coordinate
            items.append(
                PhotoAssetDescriptor(
                    localIdentifier: asset.localIdentifier,
                    filename: filename,
                    isFavorite: asset.isFavorite,
                    isScreenshot: isScreenshot,
                    isVideo: asset.mediaType == .video,
                    isICloudOnly: isICloudOnly,
                    latitude: coord?.latitude,
                    longitude: coord?.longitude,
                    createdAt: asset.creationDate ?? Date(),
                    modifiedAt: asset.modificationDate ?? asset.creationDate ?? Date()
                )
            )
        }
        return items
    }

    /// Loads a locally cached thumbnail/derivative without triggering iCloud network downloads.
    /// Falls back to `.fastFormat` if `.highQualityFormat` is not cached locally for iCloud-optimized assets.
    public func loadLocalCGImage(localIdentifier: String, maxDimension: CGFloat = 1024) -> CGImage? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetched.firstObject else { return nil }

        let targetSize = CGSize(width: maxDimension, height: maxDimension)
        for deliveryMode in [PHImageRequestOptionsDeliveryMode.highQualityFormat, .fastFormat] {
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.isNetworkAccessAllowed = false
            options.deliveryMode = deliveryMode
            options.resizeMode = .fast

            var resultCGImage: CGImage?
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                if let nsImage = image {
                    var rect = NSRect(origin: .zero, size: nsImage.size)
                    resultCGImage = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil)
                }
            }
            if let resultCGImage {
                return resultCGImage
            }
        }
        return nil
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
