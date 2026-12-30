import Foundation

public protocol EmbeddingProvider: Sendable {
    var isAvailable: Bool { get }
    var dimension: Int { get }
    func embedText(_ text: String) async throws -> [Float]?
    func embedImage(at url: URL) async throws -> [Float]?
    func unloadIfIdle() async
}

/// Default provider used when CoreML / ONNX model weights are not installed.
/// Returns `nil` so LensVault cleanly falls back to SQLite FTS5 search.
public final class FallbackEmbeddingProvider: EmbeddingProvider {
    public let contract: ModelContract

    public init(contract: ModelContract = .default) {
        self.contract = contract
    }

    public var isAvailable: Bool {
        FileManager.default.fileExists(atPath: contract.embeddingModelURL.path)
    }

    public var dimension: Int {
        contract.embeddingDimension
    }

    public func embedText(_ text: String) async throws -> [Float]? {
        nil
    }

    public func embedImage(at url: URL) async throws -> [Float]? {
        nil
    }

    public func unloadIfIdle() async {}
}
