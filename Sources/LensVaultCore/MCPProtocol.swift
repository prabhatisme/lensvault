import Foundation

public struct MCPToolDefinition: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let inputSchema: [String: String]

    public init(name: String, description: String, inputSchema: [String: String]) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public final class MCPToolRouter {
    private let store: DatabaseStore
    private let vectorIndex: VectorIndex?

    public init(store: DatabaseStore, vectorIndex: VectorIndex? = nil) {
        self.store = store
        self.vectorIndex = vectorIndex
    }

    public static let toolDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "search_media",
            description: "Search indexed photos, screenshots, and videos using FTS5 and optional vector similarity.",
            inputSchema: ["query": "string", "limit": "integer"]
        ),
        MCPToolDefinition(
            name: "get_media_details",
            description: "Return full metadata, OCR text, and transcript for a single media item ID.",
            inputSchema: ["id": "string"]
        ),
        MCPToolDefinition(
            name: "find_duplicates",
            description: "Return exact SHA-256 duplicate groups across local indexed files (excludes iCloud-only assets).",
            inputSchema: [:]
        ),
        MCPToolDefinition(
            name: "find_near_duplicates",
            description: "Return visual perceptual near-duplicate groups across Apple Photos and watched folders using Apple Vision feature prints.",
            inputSchema: ["maxDistance": "number"]
        ),
        MCPToolDefinition(
            name: "list_recent_screenshots",
            description: "List the most recent screenshots indexed by LensVault.",
            inputSchema: ["limit": "integer"]
        ),
        MCPToolDefinition(
            name: "list_geotagged_media",
            description: "List geotagged photos and videos with GPS coordinates (excludes hidden items).",
            inputSchema: ["limit": "integer"]
        )
    ]

    public func handleJSONLine(_ line: String) -> String {
        guard let data = line.data(using: .utf8),
              let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return encodeError(id: nil, code: -32700, message: "Parse error")
        }

        let id = request["id"]
        let method = request["method"] as? String ?? ""
        let params = request["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            return encodeResult(id: id, result: [
                "protocolVersion": "2024-11-05",
                "serverInfo": ["name": "lensvault-mcp", "version": "0.1.0"],
                "capabilities": ["tools": [:]]
            ])

        case "tools/list":
            let tools = Self.toolDefinitions.map { tool -> [String: Any] in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "inputSchema": [
                        "type": "object",
                        "properties": tool.inputSchema.mapValues { ["type": $0] }
                    ]
                ]
            }
            return encodeResult(id: id, result: ["tools": tools])

        case "tools/call":
            guard let name = params["name"] as? String else {
                return encodeError(id: id, code: -32602, message: "Missing tool name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            return executeTool(id: id, name: name, arguments: args)

        default:
            return encodeError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func executeTool(id: Any?, name: String, arguments: [String: Any]) -> String {
        do {
            switch name {
            case "search_media":
                let query = arguments["query"] as? String ?? ""
                let limit = arguments["limit"] as? Int ?? 20
                let ftsHits = try store.searchFTS(query: query, limit: limit)
                let fused = HybridRanker.fuse(ftsIDs: ftsHits.map(\.id), vectorIDs: [], limit: limit)
                var items: [[String: Any]] = []
                for hit in fused {
                    if let item = try store.fetchItem(id: hit.id) {
                        items.append(serializeItem(item, score: hit.score))
                    }
                }
                return encodeToolText(id: id, payload: ["results": items])

            case "get_media_details":
                guard let itemID = arguments["id"] as? String else {
                    return encodeError(id: id, code: -32602, message: "Missing required argument: id")
                }
                guard let item = try store.fetchItem(id: itemID), !item.isHidden else {
                    return encodeToolText(id: id, payload: ["found": false])
                }
                return encodeToolText(id: id, payload: ["found": true, "item": serializeItem(item, score: nil)])

            case "find_duplicates":
                let groups = try store.findDuplicateGroups()
                let serialized = groups.map { group -> [String: Any] in
                    [
                        "sha256": group.sha256,
                        "fileSize": group.fileSize,
                        "itemIDs": group.itemIDs,
                        "filePaths": group.filePaths
                    ]
                }
                return encodeToolText(id: id, payload: ["groups": serialized])

            case "find_near_duplicates":
                let maxDist = Float((arguments["maxDistance"] as? Double) ?? 0.35)
                let groups = try store.findNearDuplicateGroups(maxDistance: maxDist)
                let serialized = groups.map { group -> [String: Any] in
                    [
                        "id": group.id,
                        "itemIDs": group.itemIDs,
                        "filenames": group.filenames,
                        "maxDistance": Double(group.maxDistance),
                        "spansSources": group.spansSources
                    ]
                }
                return encodeToolText(id: id, payload: ["groups": serialized])

            case "list_recent_screenshots":
                let limit = arguments["limit"] as? Int ?? 20
                let screenshots = try store.listRecentScreenshots(limit: limit)
                return encodeToolText(id: id, payload: [
                    "screenshots": screenshots.map { serializeItem($0, score: nil) }
                ])

            case "list_geotagged_media":
                let limit = arguments["limit"] as? Int ?? 100
                let geotagged = try store.fetchGeotaggedItems(limit: limit)
                return encodeToolText(id: id, payload: [
                    "items": geotagged.map { serializeItem($0, score: nil) }
                ])

            default:
                return encodeError(id: id, code: -32602, message: "Unknown tool: \(name)")
            }
        } catch {
            return encodeError(id: id, code: -32000, message: error.localizedDescription)
        }
    }

    private func serializeItem(_ item: MediaItem, score: Double?) -> [String: Any] {
        var dict: [String: Any] = [
            "id": item.id,
            "sourceType": item.sourceType.rawValue,
            "filename": item.filename,
            "fileSize": item.fileSize,
            "isICloudOnly": item.isICloudOnly,
            "hasFaces": item.hasFaces,
            "isFavorite": item.isFavorite,
            "isScreenshot": item.isScreenshot,
            "isVideo": item.isVideo,
            "ocrText": item.ocrText,
            "transcriptText": item.transcriptText,
            "visualTags": item.visualTags
        ]
        if let filePath = item.filePath { dict["filePath"] = filePath }
        if let phID = item.phAssetLocalIdentifier { dict["phAssetLocalIdentifier"] = phID }
        if let lat = item.latitude { dict["latitude"] = lat }
        if let lon = item.longitude { dict["longitude"] = lon }
        if let score { dict["score"] = score }
        return dict
    }

    private func encodeToolText(id: Any?, payload: [String: Any]) -> String {
        let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        let text = String(data: jsonData, encoding: .utf8) ?? "{}"
        return encodeResult(id: id, result: [
            "content": [["type": "text", "text": text]]
        ])
    }

    private func encodeResult(id: Any?, result: [String: Any]) -> String {
        var response: [String: Any] = ["jsonrpc": "2.0", "result": result]
        response["id"] = id ?? NSNull()
        return stringify(response)
    }

    private func encodeError(id: Any?, code: Int, message: String) -> String {
        var response: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": code, "message": message]
        ]
        response["id"] = id ?? NSNull()
        return stringify(response)
    }

    private func stringify(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
