import CoreGraphics
import Foundation
import ImageIO

public enum PDFExporterError: Error, LocalizedError {
    case noImagesProvided
    case contextCreationFailed(URL)
    case unreadableImage(URL)

    public var errorDescription: String? {
        switch self {
        case .noImagesProvided: return "No images provided for PDF export."
        case .contextCreationFailed(let url): return "Could not create PDF at \(url.path)"
        case .unreadableImage(let url): return "Could not read image at \(url.path)"
        }
    }
}

/// Combines local images into a multi-page PDF using native CoreGraphics + ImageIO.
public enum PDFExporter {
    public static func combineImages(_ imageURLs: [URL], to destinationURL: URL) throws {
        guard !imageURLs.isEmpty else {
            throw PDFExporterError.noImagesProvided
        }

        var defaultBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdfContext = CGContext(destinationURL as CFURL, mediaBox: &defaultBox, nil) else {
            throw PDFExporterError.contextCreationFailed(destinationURL)
        }

        for url in imageURLs {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw PDFExporterError.unreadableImage(url)
            }

            let pageRect = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: NSValue(rect: pageRect)
            ]
            pdfContext.beginPDFPage(pageInfo as CFDictionary)
            pdfContext.draw(cgImage, in: pageRect)
            pdfContext.endPDFPage()
        }

        pdfContext.closePDF()
    }
}
