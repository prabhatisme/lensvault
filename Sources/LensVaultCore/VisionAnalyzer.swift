import CoreGraphics
import Foundation
import ImageIO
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
    public let featurePrintData: Data?
    public let visualTags: String

    public init(
        ocrText: String,
        hasFaces: Bool,
        blocks: [OCRTextBlock] = [],
        featurePrintData: Data? = nil,
        visualTags: String = ""
    ) {
        self.ocrText = ocrText
        self.hasFaces = hasFaces
        self.blocks = blocks
        self.featurePrintData = featurePrintData
        self.visualTags = visualTags
    }
}

/// Hardware-accelerated Apple Vision OCR, face-presence detection, and perceptual feature prints
/// with an automatic pure-CPU CoreGraphics perceptual fallback for headless/sandboxed environments.
public enum VisionAnalyzer {
    private static let visionMagic = Data([0x56, 0x4E, 0x46, 0x50]) // "VNFP"
    private static let cpuMagic = Data([0x4C, 0x56, 0x46, 0x50])    // "LVFP"

    public static func analyzeImage(at url: URL) throws -> VisionAnalysisResult {
        let handler = VNImageRequestHandler(url: url, options: [:])
        let fallbackCGImage = loadCGImage(at: url)
        return try performAnalysis(with: handler, fallbackCGImage: fallbackCGImage)
    }

    public static func analyzeCGImage(_ cgImage: CGImage) throws -> VisionAnalysisResult {
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        return try performAnalysis(with: handler, fallbackCGImage: cgImage)
    }

    public static func recognizeTextBlocks(at url: URL) throws -> [OCRTextBlock] {
        try analyzeImage(at: url).blocks
    }

    public static func featurePrintData(for url: URL) throws -> Data? {
        do {
            let handler = VNImageRequestHandler(url: url, options: [:])
            let request = VNGenerateImageFeaturePrintRequest()
            try handler.perform([request])
            if let observation = request.results?.first as? VNFeaturePrintObservation,
               let archived = try? NSKeyedArchiver.archivedData(withRootObject: observation, requiringSecureCoding: true) {
                return visionMagic + archived
            }
        } catch {
            // Fall through to pure-CPU perceptual fingerprint if IOSurface/Vision is unavailable.
        }
        guard let cgImage = loadCGImage(at: url) else { return nil }
        return cpuPerceptualFingerprint(for: cgImage)
    }

    public static func featurePrintData(for cgImage: CGImage) throws -> Data? {
        do {
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            let request = VNGenerateImageFeaturePrintRequest()
            try handler.perform([request])
            if let observation = request.results?.first as? VNFeaturePrintObservation,
               let archived = try? NSKeyedArchiver.archivedData(withRootObject: observation, requiringSecureCoding: true) {
                return visionMagic + archived
            }
        } catch {
            // Fall through to pure-CPU perceptual fingerprint if IOSurface/Vision is unavailable.
        }
        return cpuPerceptualFingerprint(for: cgImage)
    }

    public static func featurePrintDistance(between lhs: Data, and rhs: Data) -> Float? {
        if lhs.starts(with: visionMagic) && rhs.starts(with: visionMagic) {
            let payloadA = lhs.dropFirst(4)
            let payloadB = rhs.dropFirst(4)
            guard let obsA = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: payloadA),
                  let obsB = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: payloadB) else {
                return nil
            }
            var distance: Float = 0
            do {
                try obsA.computeDistance(&distance, to: obsB)
                return distance
            } catch {
                return nil
            }
        }

        if lhs.starts(with: cpuMagic) && rhs.starts(with: cpuMagic) {
            let vecA = decodeCPUFingerprint(lhs)
            let vecB = decodeCPUFingerprint(rhs)
            guard !vecA.isEmpty, vecA.count == vecB.count else { return nil }
            var sumSq: Float = 0
            for i in 0..<vecA.count {
                let d = vecA[i] - vecB[i]
                sumSq += d * d
            }
            return sqrt(sumSq / Float(vecA.count))
        }

        // Legacy unprefixed VNFeaturePrintObservation compatibility
        if let obsA = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: lhs),
           let obsB = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: rhs) {
            var distance: Float = 0
            if (try? obsA.computeDistance(&distance, to: obsB)) != nil {
                return distance
            }
        }
        return nil
    }

    private static func performAnalysis(
        with handler: VNImageRequestHandler,
        fallbackCGImage: CGImage?
    ) throws -> VisionAnalysisResult {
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
        let featurePrintRequest = VNGenerateImageFeaturePrintRequest()
        let classifyRequest = VNClassifyImageRequest()

        var featurePrintData: Data?
        var hasFaces = false
        var visualTags = ""

        do {
            try handler.perform([textRequest, faceRequest, featurePrintRequest, classifyRequest])
            hasFaces = (faceRequest.results?.isEmpty == false)
            if let observation = featurePrintRequest.results?.first as? VNFeaturePrintObservation,
               let archived = try? NSKeyedArchiver.archivedData(withRootObject: observation, requiringSecureCoding: true) {
                featurePrintData = visionMagic + archived
            }
            visualTags = extractVisualTags(from: classifyRequest)
        } catch {
            // If featurePrint/classify fails in a headless/sandboxed runner, still run OCR + face detection.
            try? handler.perform([textRequest, faceRequest])
            hasFaces = (faceRequest.results?.isEmpty == false)
            try? handler.perform([classifyRequest])
            visualTags = extractVisualTags(from: classifyRequest)
        }

        if featurePrintData == nil, let cgImage = fallbackCGImage {
            featurePrintData = cpuPerceptualFingerprint(for: cgImage)
        }

        let ocrText = blocks.map(\.text).joined(separator: "\n")
        return VisionAnalysisResult(
            ocrText: ocrText,
            hasFaces: hasFaces,
            blocks: blocks,
            featurePrintData: featurePrintData,
            visualTags: visualTags
        )
    }

    private static func extractVisualTags(from request: VNClassifyImageRequest) -> String {
        guard let observations = request.results else { return "" }
        let labels = observations
            .filter { $0.confidence >= 0.15 }
            .sorted { $0.confidence > $1.confidence }
            .prefix(12)
            .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
        return labels.joined(separator: ", ")
    }

    private static func loadCGImage(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Pure-CPU 16x16 grayscale perceptual fingerprint (256 normalized floats).
    private static func cpuPerceptualFingerprint(for cgImage: CGImage) -> Data? {
        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: &pixels,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var floats = pixels.map { Float($0) / 255.0 }
        let mean = floats.reduce(0, +) / Float(floats.count)
        let centered = floats.map { $0 - mean }
        let variance = centered.reduce(0) { $0 + $1 * $1 } / Float(centered.count)
        let std = max(sqrt(variance), 1e-4)
        floats = centered.map { $0 / std }

        var data = cpuMagic
        floats.withUnsafeBufferPointer { ptr in
            data.append(UnsafeBufferPointer(start: UnsafeRawPointer(ptr.baseAddress!).assumingMemoryBound(to: UInt8.self), count: ptr.count * MemoryLayout<Float>.size))
        }
        return data
    }

    private static func decodeCPUFingerprint(_ data: Data) -> [Float] {
        guard data.starts(with: cpuMagic) else { return [] }
        let payload = data.dropFirst(4)
        let count = payload.count / MemoryLayout<Float>.size
        guard count > 0 else { return [] }
        return payload.withUnsafeBytes { raw in
            let buffer = raw.bindMemory(to: Float.self)
            return Array(buffer.prefix(count))
        }
    }
}
