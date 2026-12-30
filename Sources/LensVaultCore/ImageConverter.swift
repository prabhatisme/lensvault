import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum SupportedExportFormat: String, CaseIterable, Sendable {
    case heic
    case png
    case jpeg

    public var utType: UTType {
        switch self {
        case .heic: return .heic
        case .png: return .png
        case .jpeg: return .jpeg
        }
    }

    public var fileExtension: String {
        switch self {
        case .heic: return "heic"
        case .png: return "png"
        case .jpeg: return "jpg"
        }
    }
}

public enum ImageConverterError: Error, LocalizedError {
    case unreadableSource(URL)
    case destinationCreationFailed(URL)
    case finalizeFailed(URL)

    public var errorDescription: String? {
        switch self {
        case .unreadableSource(let url): return "Could not read image at \(url.path)"
        case .destinationCreationFailed(let url): return "Could not create destination image at \(url.path)"
        case .finalizeFailed(let url): return "Failed to write converted image to \(url.path)"
        }
    }
}

/// Native ImageIO converter for MVP formats (HEIC, PNG, JPEG; WebP export deferred to V1.1).
public enum ImageConverter {
    public static func convert(
        sourceURL: URL,
        destinationURL: URL,
        format: SupportedExportFormat,
        quality: Double = 0.9
    ) throws {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ImageConverterError.unreadableSource(sourceURL)
        }

        guard let destination = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            format.utType.identifier as CFString,
            1,
            nil
        ) else {
            throw ImageConverterError.destinationCreationFailed(destinationURL)
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageConverterError.finalizeFailed(destinationURL)
        }
    }
}
