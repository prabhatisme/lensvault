import Foundation

public enum MediaSourceType: String, Codable, Sendable {
    case photokit
    case filesystem
}

public struct MediaItem: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let sourceType: MediaSourceType
    public let phAssetLocalIdentifier: String?
    public let filePath: String?
    public let filename: String
    public let fileSize: Int64
    public let sha256: String?
    public let isICloudOnly: Bool
    public let hasFaces: Bool
    public let isFavorite: Bool
    public let isScreenshot: Bool
    public let isVideo: Bool
    public let isHidden: Bool
    public let ocrText: String
    public let transcriptText: String
    public let visualTags: String
    public let latitude: Double?
    public let longitude: Double?
    public let createdAt: Date
    public let modifiedAt: Date

    public var hasLocation: Bool {
        latitude != nil && longitude != nil
    }

    public init(
        id: String,
        sourceType: MediaSourceType,
        phAssetLocalIdentifier: String? = nil,
        filePath: String? = nil,
        filename: String,
        fileSize: Int64 = 0,
        sha256: String? = nil,
        isICloudOnly: Bool = false,
        hasFaces: Bool = false,
        isFavorite: Bool = false,
        isScreenshot: Bool = false,
        isVideo: Bool = false,
        isHidden: Bool = false,
        ocrText: String = "",
        transcriptText: String = "",
        visualTags: String = "",
        latitude: Double? = nil,
        longitude: Double? = nil,
        createdAt: Date = Date(),
        modifiedAt: Date = Date()
    ) {
        self.id = id
        self.sourceType = sourceType
        self.phAssetLocalIdentifier = phAssetLocalIdentifier
        self.filePath = filePath
        self.filename = filename
        self.fileSize = fileSize
        self.sha256 = sha256
        self.isICloudOnly = isICloudOnly
        self.hasFaces = hasFaces
        self.isFavorite = isFavorite
        self.isScreenshot = isScreenshot
        self.isVideo = isVideo
        self.isHidden = isHidden
        self.ocrText = ocrText
        self.transcriptText = transcriptText
        self.visualTags = visualTags
        self.latitude = latitude
        self.longitude = longitude
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }
}

public struct SearchResult: Identifiable, Codable, Equatable, Sendable {
    public let item: MediaItem
    public let score: Double
    public let matchedByFTS: Bool
    public let matchedByVector: Bool

    public var id: String { item.id }

    public init(item: MediaItem, score: Double, matchedByFTS: Bool, matchedByVector: Bool) {
        self.item = item
        self.score = score
        self.matchedByFTS = matchedByFTS
        self.matchedByVector = matchedByVector
    }
}

public struct DuplicateGroup: Identifiable, Codable, Equatable, Sendable {
    public let sha256: String
    public let fileSize: Int64
    public let itemIDs: [String]
    public let filePaths: [String]

    public var id: String { sha256 }

    public init(sha256: String, fileSize: Int64, itemIDs: [String], filePaths: [String]) {
        self.sha256 = sha256
        self.fileSize = fileSize
        self.itemIDs = itemIDs
        self.filePaths = filePaths
    }
}

public struct NearDuplicateGroup: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let itemIDs: [String]
    public let filenames: [String]
    public let maxDistance: Float
    public let spansSources: Bool

    public init(id: String, itemIDs: [String], filenames: [String], maxDistance: Float, spansSources: Bool) {
        self.id = id
        self.itemIDs = itemIDs
        self.filenames = filenames
        self.maxDistance = maxDistance
        self.spansSources = spansSources
    }
}

public struct BatchConversionSummary: Equatable, Sendable {
    public let convertedCount: Int
    public let skippedCount: Int
    public let failedCount: Int
    public let outputURLs: [URL]

    public init(convertedCount: Int, skippedCount: Int, failedCount: Int, outputURLs: [URL]) {
        self.convertedCount = convertedCount
        self.skippedCount = skippedCount
        self.failedCount = failedCount
        self.outputURLs = outputURLs
    }
}

public struct ModelContract: Sendable {
    public let modelsDirectory: URL
    public let embeddingModelFilename: String
    public let embeddingDimension: Int
    public let requiresL2Normalization: Bool
    public let inputTensorName: String
    public let outputTensorName: String

    public static var `default`: ModelContract {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return ModelContract(
            modelsDirectory: appSupport.appendingPathComponent("LensVault/models", isDirectory: true),
            embeddingModelFilename: "siglip2-base.mlpackage",
            embeddingDimension: 768,
            requiresL2Normalization: true,
            inputTensorName: "input",
            outputTensorName: "embedding"
        )
    }

    public var embeddingModelURL: URL {
        modelsDirectory.appendingPathComponent(embeddingModelFilename)
    }
}
