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
    /// Automatically skips iCloud-only assets and items without a local file path.
    public static func findDuplicates(in items: [MediaItem]) throws -> [DuplicateGroup] {
        let localCandidates = items.filter { !$0.isICloudOnly && $0.filePath != nil && $0.fileSize > 0 }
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
}
