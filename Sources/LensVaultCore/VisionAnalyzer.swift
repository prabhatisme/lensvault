import CoreGraphics
import Foundation
import Vision

public struct OCRTextBlock: Equatable, Sendable {
    public let text: String
    /// Normalized Vision bounding box (0...1, origin at bottom-left — matches PDF coordinates).
    public let boundingBox: CGRect

    public init(text: String, boundingBox: CGRect) {
        self.text = text
        self.boundingBox = boundingBox
    }
}

public struct VisionAnalysisResult: Equatable, Sendable {
    public let ocrText: String
    public let hasFaces: Bool
    public let blocks: [OCRTextBlock]

    public init(ocrText: String, hasFaces: Bool, blocks: [OCRTextBlock] = []) {
        self.ocrText = ocrText
        self.hasFaces = hasFaces
        self.blocks = blocks
    }
}

/// Hardware-accelerated Apple Vision OCR and face-presence detection (zero downloads).
public enum VisionAnalyzer {
    public static func analyzeImage(at url: URL) throws -> VisionAnalysisResult {
        let handler = VNImageRequestHandler(url: url, options: [:])
        return try performAnalysis(with: handler)
    }

    public static func analyzeCGImage(_ cgImage: CGImage) throws -> VisionAnalysisResult {
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        return try performAnalysis(with: handler)
    }

    public static func recognizeTextBlocks(at url: URL) throws -> [OCRTextBlock] {
        try analyzeImage(at: url).blocks
    }

    private static func performAnalysis(with handler: VNImageRequestHandler) throws -> VisionAnalysisResult {
        var blocks: [OCRTextBlock] = []
        let textRequest = VNRecognizeTextRequest { request, _ in
            guard let observations = request.results as? [VNRecognizedTextObservation] else { return }
            blocks = observations.compactMap { obs in
                guard let candidate = obs.topCandidates(1).first else { return nil }
                return OCRTextBlock(text: candidate.string, boundingBox: obs.boundingBox)
            }
        }
        textRequest.recognitionLevel = .accurate
        textRequest.usesLanguageCorrection = true

        let faceRequest = VNDetectFaceRectanglesRequest()

        try handler.perform([textRequest, faceRequest])

        let hasFaces = (faceRequest.results?.isEmpty == false)
        let ocrText = blocks.map(\.text).joined(separator: "\n")
        return VisionAnalysisResult(ocrText: ocrText, hasFaces: hasFaces, blocks: blocks)
    }
}
