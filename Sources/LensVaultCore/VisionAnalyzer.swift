import CoreGraphics
import Foundation
import Vision

public struct VisionAnalysisResult: Equatable, Sendable {
    public let ocrText: String
    public let hasFaces: Bool

    public init(ocrText: String, hasFaces: Bool) {
        self.ocrText = ocrText
        self.hasFaces = hasFaces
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

    private static func performAnalysis(with handler: VNImageRequestHandler) throws -> VisionAnalysisResult {
        var recognizedLines: [String] = []
        let textRequest = VNRecognizeTextRequest { request, _ in
            guard let observations = request.results as? [VNRecognizedTextObservation] else { return }
            recognizedLines = observations.compactMap { $0.topCandidates(1).first?.string }
        }
        textRequest.recognitionLevel = .accurate
        textRequest.usesLanguageCorrection = true

        let faceRequest = VNDetectFaceRectanglesRequest()

        try handler.perform([textRequest, faceRequest])

        let hasFaces = (faceRequest.results?.isEmpty == false)
        let ocrText = recognizedLines.joined(separator: "\n")
        return VisionAnalysisResult(ocrText: ocrText, hasFaces: hasFaces)
    }
}
