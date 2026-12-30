import CryptoKit
import Foundation

public enum DuplicateFinder {
    /// Computes streaming SHA-256 hex digest for a local file.
    public static func sha256Hex(for url: URL, chunkSize: Int = 1_048_576) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let data = handle.readData(ofLength: chunkSize)
            if data.isEmpty { return false }
            hasher.update(data: data)
            return true
        }) {}

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Finds exact duplicates using a file-size pre-filter before SHA-256 hashing.
    /// Automatically skips iCloud-only assets, hidden items, and items without a local file path.
    public static func findDuplicates(in items: [MediaItem]) throws -> [DuplicateGroup] {
        let localCandidates = items.filter { !$0.isICloudOnly && !$0.isHidden && $0.filePath != nil && $0.fileSize > 0 }
        let bySize = Dictionary(grouping: localCandidates, by: \.fileSize)

        var byHash: [String: [MediaItem]] = [:]
        for (_, sameSizeItems) in bySize where sameSizeItems.count > 1 {
            for item in sameSizeItems {
                let hash: String
                if let existing = item.sha256, !existing.isEmpty {
                    hash = existing
                } else if let path = item.filePath {
                    hash = try sha256Hex(for: URL(fileURLWithPath: path))
                } else {
                    continue
                }
                byHash[hash, default: []].append(item)
            }
        }

        return byHash
            .filter { $0.value.count > 1 }
            .map { hash, group in
                let sorted = group.sorted { $0.id < $1.id }
                return DuplicateGroup(
                    sha256: hash,
                    fileSize: sorted.first?.fileSize ?? 0,
                    itemIDs: sorted.map(\.id),
                    filePaths: sorted.compactMap(\.filePath)
                )
            }
            .sorted { lhs, rhs in
                if lhs.fileSize != rhs.fileSize { return lhs.fileSize > rhs.fileSize }
                return lhs.sha256 < rhs.sha256
            }
    }

    /// Clusters visually similar or re-compressed near-duplicates across both Apple Photos and watched folders
    /// using Apple Vision feature prints (with automatic pure-CPU perceptual fallback).
    public static func findNearDuplicates(
        items: [(item: MediaItem, featurePrintData: Data)],
        maxDistance: Float = 0.35
    ) -> [NearDuplicateGroup] {
        let eligible = items.filter { !$0.item.isHidden && !$0.item.isICloudOnly && !$0.featurePrintData.isEmpty }
        let count = eligible.count
        guard count > 1 else { return [] }

        var parent = Array(0..<count)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r {
                parent[r] = parent[parent[r]]
                r = parent[r]
            }
            return r
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        var edgeMaxDistance: [Int: Float] = [:]
        for i in 0..<(count - 1) {
            for j in (i + 1)..<count {
                if let dist = VisionAnalyzer.featurePrintDistance(
                    between: eligible[i].featurePrintData,
                    and: eligible[j].featurePrintData
                ), dist <= maxDistance {
                    union(i, j)
                    let root = find(i)
                    edgeMaxDistance[root] = max(edgeMaxDistance[root] ?? 0, dist)
                }
            }
        }

        var clusters: [Int: [MediaItem]] = [:]
        var clusterMaxDist: [Int: Float] = [:]
        for i in 0..<count {
            let root = find(i)
            clusters[root, default: []].append(eligible[i].item)
            if let d = edgeMaxDistance[i] {
                clusterMaxDist[root] = max(clusterMaxDist[root] ?? 0, d)
            }
            if let d = edgeMaxDistance[root] {
                clusterMaxDist[root] = max(clusterMaxDist[root] ?? 0, d)
            }
        }

        return clusters.compactMap { root, members -> NearDuplicateGroup? in
            guard members.count > 1 else { return nil }
            let sorted = members.sorted { $0.id < $1.id }
            let sources = Set(sorted.map(\.sourceType))
            let spansSources = sources.count > 1
            return NearDuplicateGroup(
                id: sorted.map(\.id).joined(separator: "|"),
                itemIDs: sorted.map(\.id),
                filenames: sorted.map(\.filename),
                maxDistance: clusterMaxDist[root] ?? 0,
                spansSources: spansSources
            )
        }
        .sorted { lhs, rhs in
            if lhs.spansSources != rhs.spansSources { return lhs.spansSources && !rhs.spansSources }
            if lhs.itemIDs.count != rhs.itemIDs.count { return lhs.itemIDs.count > rhs.itemIDs.count }
            return lhs.maxDistance < rhs.maxDistance
        }
    }
}
