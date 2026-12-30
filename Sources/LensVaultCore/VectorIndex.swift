import Accelerate
import Foundation

/// Stores L2-normalized Float16 vectors and runs chunked Float32 Accelerate (`vDSP_mmul`) cosine search.
public final class VectorIndex {
    public let dimension: Int
    private var itemIDs: [String] = []
    private var idToRow: [String: Int] = [:]
    private var storage: [Float16] = []

    public init(dimension: Int) {
        precondition(dimension > 0, "Embedding dimension must be positive")
        self.dimension = dimension
    }

    public var count: Int { itemIDs.count }

    public func upsert(id: String, vector: [Float]) {
        precondition(vector.count == dimension, "Vector dimension mismatch")
        let normalized = Self.l2Normalize(vector)
        let quantized = normalized.map { Float16($0) }

        if let row = idToRow[id] {
            let base = row * dimension
            for i in 0..<dimension {
                storage[base + i] = quantized[i]
            }
        } else {
            let row = itemIDs.count
            idToRow[id] = row
            itemIDs.append(id)
            storage.append(contentsOf: quantized)
        }
    }

    /// Computes cosine similarity via chunked Float16 -> Float32 conversion and `vDSP_mmul`.
    public func search(query: [Float], topK: Int = 50, chunkRows: Int = 4096) -> [(id: String, score: Float)] {
        guard !itemIDs.isEmpty, query.count == dimension, topK > 0 else { return [] }
        let q = Self.l2Normalize(query)

        var scores = [Float](repeating: 0, count: itemIDs.count)
        let totalRows = itemIDs.count
        var rowOffset = 0
        var chunkBuffer = [Float](repeating: 0, count: min(chunkRows, totalRows) * dimension)

        while rowOffset < totalRows {
            let rows = min(chunkRows, totalRows - rowOffset)
            let countFloats = rows * dimension
            let storageOffset = rowOffset * dimension

            for i in 0..<countFloats {
                chunkBuffer[i] = Float(storage[storageOffset + i])
            }

            q.withUnsafeBufferPointer { qPtr in
                chunkBuffer.withUnsafeBufferPointer { mPtr in
                    scores.withUnsafeMutableBufferPointer { sPtr in
                        vDSP_mmul(
                            mPtr.baseAddress!,
                            1,
                            qPtr.baseAddress!,
                            1,
                            sPtr.baseAddress! + rowOffset,
                            1,
                            vDSP_Length(rows),
                            1,
                            vDSP_Length(dimension)
                        )
                    }
                }
            }

            rowOffset += rows
        }

        return zip(itemIDs, scores)
            .sorted { $0.1 > $1.1 }
            .prefix(topK)
            .map { (id: $0.0, score: $0.1) }
    }

    public static func l2Normalize(_ vector: [Float]) -> [Float] {
        var sumSquares: Float = 0
        vDSP_svesq(vector, 1, &sumSquares, vDSP_Length(vector.count))
        let norm = sqrt(sumSquares)
        guard norm > 0 else { return vector }
        var divisor = norm
        var output = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &divisor, &output, 1, vDSP_Length(vector.count))
        return output
    }
}

public enum HybridRanker {
    /// Reciprocal Rank Fusion (RRF) merging FTS5 and vector ranked IDs.
    /// Falls back cleanly to FTS5-only when `vectorIDs` is empty.
    public static func fuse(
        ftsIDs: [String],
        vectorIDs: [String],
        k: Double = 60.0,
        limit: Int = 50
    ) -> [(id: String, score: Double, matchedByFTS: Bool, matchedByVector: Bool)] {
        var scoreMap: [String: Double] = [:]
        var ftsSet = Set<String>()
        var vecSet = Set<String>()

        for (index, id) in ftsIDs.enumerated() {
            ftsSet.insert(id)
            scoreMap[id, default: 0] += 1.0 / (k + Double(index + 1))
        }

        for (index, id) in vectorIDs.enumerated() {
            vecSet.insert(id)
            scoreMap[id, default: 0] += 1.0 / (k + Double(index + 1))
        }

        return scoreMap
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(limit)
            .map { (id: $0.key, score: $0.value, matchedByFTS: ftsSet.contains($0.key), matchedByVector: vecSet.contains($0.key)) }
    }
}
