import CoreGraphics
import CoreText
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

/// Combines local images into a multi-page searchable PDF with an invisible embedded Vision OCR text layer.
public enum PDFExporter {
    public static func combineImages(
        _ imageURLs: [URL],
        to destinationURL: URL,
        embedSearchableOCR: Bool = true,
        precomputedBlocks: [URL: [OCRTextBlock]] = [:]
    ) throws {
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

            let pageWidth = CGFloat(cgImage.width)
            let pageHeight = CGFloat(cgImage.height)
            let pageRect = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: NSValue(rect: pageRect)
            ]

            pdfContext.beginPDFPage(pageInfo as CFDictionary)
            pdfContext.draw(cgImage, in: pageRect)

            if embedSearchableOCR {
                let blocks: [OCRTextBlock]
                if let provided = precomputedBlocks[url] {
                    blocks = provided
                } else {
                    blocks = (try? VisionAnalyzer.recognizeTextBlocks(at: url)) ?? []
                }
                drawInvisibleOCRBlocks(blocks, in: pdfContext, pageSize: CGSize(width: pageWidth, height: pageHeight))
            }

            pdfContext.endPDFPage()
        }

        pdfContext.closePDF()
    }

    private static func drawInvisibleOCRBlocks(_ blocks: [OCRTextBlock], in context: CGContext, pageSize: CGSize) {
        guard !blocks.isEmpty else { return }
        context.saveGState()
        context.setTextDrawingMode(.invisible)
        context.textMatrix = .identity

        for block in blocks where !block.text.isEmpty {
            let x = block.boundingBox.origin.x * pageSize.width
            let y = block.boundingBox.origin.y * pageSize.height
            let boxHeight = max(8.0, block.boundingBox.size.height * pageSize.height)
            let font = CTFontCreateWithName("Helvetica" as CFString, boxHeight * 0.85, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font
            ]
            let attrString = NSAttributedString(string: block.text, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrString)
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
        }

        context.restoreGState()
    }
}
