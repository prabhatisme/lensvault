import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum SupportedExportFormat: String, CaseIterable, Identifiable, Sendable {
    case heic
    case png
    case jpeg
    case tiff
    case avif
    case webp

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .heic: return "HEIC"
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        case .tiff: return "TIFF"
        case .avif: return "AVIF"
        case .webp: return "WebP"
        }
    }

    public var utType: UTType {
        switch self {
        case .heic: return .heic
        case .png: return .png
        case .jpeg: return .jpeg
        case .tiff: return .tiff
        case .avif: return UTType("public.avif") ?? .heic
        case .webp: return .webP
        }
    }

    public var fileExtension: String {
        switch self {
        case .heic: return "heic"
        case .png: return "png"
        case .jpeg: return "jpg"
        case .tiff: return "tiff"
        case .avif: return "avif"
        case .webp: return "webp"
        }
    }

    public var isNativeImageIOWritable: Bool {
        let supported = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        return supported.contains(utType.identifier)
    }

    public var isAvailableOnSystem: Bool {
        if isNativeImageIOWritable { return true }
        if self == .webp {
            return ImageConverter.findCWebPExecutable() != nil
        }
        return false
    }
}

public enum ImageConverterError: Error, LocalizedError {
    case unreadableSource(URL)
    case unsupportedFormat(SupportedExportFormat)
    case destinationCreationFailed(URL)
    case finalizeFailed(URL)

    public var errorDescription: String? {
        switch self {
        case .unreadableSource(let url):
            return "Could not read image at \(url.path)"
        case .unsupportedFormat(let format):
            if format == .webp {
                return "WebP encoding requires cwebp (install via 'brew install webp')."
            }
            return "\(format.displayName) encoding is not supported on this macOS version."
        case .destinationCreationFailed(let url):
            return "Could not create destination image at \(url.path)"
        case .finalizeFailed(let url):
            return "Failed to write converted image to \(url.path)"
        }
    }
}

/// Native ImageIO converter for HEIC, PNG, JPEG, TIFF, and AVIF, plus optional cwebp bridge for WebP.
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
        try convert(cgImage: cgImage, destinationURL: destinationURL, format: format, quality: quality)
    }

    public static func convert(
        cgImage: CGImage,
        destinationURL: URL,
        format: SupportedExportFormat,
        quality: Double = 0.9
    ) throws {
        if format == .webp && !format.isNativeImageIOWritable {
            try convertViaCWebP(cgImage: cgImage, destinationURL: destinationURL, quality: quality)
            return
        }

        guard format.isNativeImageIOWritable else {
            throw ImageConverterError.unsupportedFormat(format)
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
            kCGImageDestinationLossyCompressionQuality: max(0.1, min(1.0, quality))
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageConverterError.finalizeFailed(destinationURL)
        }
    }

    /// Batch converts local image URLs into `destinationDirectory`, auto-deduplicating colliding filenames.
    public static func batchConvert(
        sourceURLs: [URL],
        destinationDirectory: URL,
        format: SupportedExportFormat,
        quality: Double = 0.9
    ) throws -> BatchConversionSummary {
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        var converted = 0
        var failed = 0
        var outputURLs: [URL] = []

        for sourceURL in sourceURLs {
            let baseName = sourceURL.deletingPathExtension().lastPathComponent
            let destURL = uniqueDestinationURL(
                in: destinationDirectory,
                baseName: baseName,
                extension: format.fileExtension
            )
            do {
                try convert(sourceURL: sourceURL, destinationURL: destURL, format: format, quality: quality)
                converted += 1
                outputURLs.append(destURL)
            } catch {
                failed += 1
            }
        }

        return BatchConversionSummary(
            convertedCount: converted,
            skippedCount: 0,
            failedCount: failed,
            outputURLs: outputURLs
        )
    }

    public static func uniqueDestinationURL(in directory: URL, baseName: String, extension ext: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    static func findCWebPExecutable() -> URL? {
        let candidates = ["/opt/homebrew/bin/cwebp", "/usr/local/bin/cwebp"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func convertViaCWebP(cgImage: CGImage, destinationURL: URL, quality: Double) throws {
        guard let cwebpURL = findCWebPExecutable() else {
            throw ImageConverterError.unsupportedFormat(.webp)
        }
        let tempPNG = FileManager.default.temporaryDirectory
            .appendingPathComponent("lensvault-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempPNG) }

        try convert(cgImage: cgImage, destinationURL: tempPNG, format: .png, quality: 1.0)

        let process = Process()
        process.executableURL = cwebpURL
        let qInt = Int(max(1, min(100, (quality * 100).rounded())))
        process.arguments = ["-quiet", "-q", "\(qInt)", tempPNG.path, "-o", destinationURL.path]
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw ImageConverterError.finalizeFailed(destinationURL)
        }
    }
}
