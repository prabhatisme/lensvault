import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import LensVaultCore

@Test func sqliteWALAndFTS5Search() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let dbPath = tempDir.appendingPathComponent("test.db").path
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = try DatabaseStore(path: dbPath)
    #expect(try store.currentJournalMode().lowercased() == "wal")

    let item = MediaItem(
        id: "pk-1",
        sourceType: .photokit,
        phAssetLocalIdentifier: "ABC-123/L0/001",
        filename: "IMG_2042.HEIC",
        fileSize: 1024,
        isScreenshot: true,
        ocrText: "Invoice total 499 INR Gurugram",
        transcriptText: "quarterly review notes"
    )
    try store.upsert(item)

    let hits = try store.searchFTS(query: "Gurugram")
    #expect(hits.first?.id == "pk-1")

    let screenshots = try store.listRecentScreenshots(limit: 10)
    #expect(screenshots.count == 1)
    #expect(screenshots.first?.phAssetLocalIdentifier == "ABC-123/L0/001")
}

@Test func hiddenAlbumExcludesItemsFromTimelineSearchAndMCP() throws {
    let store = try DatabaseStore(path: ":memory:")
    let secret = MediaItem(
        id: "secret-1",
        sourceType: .filesystem,
        filePath: "/tmp/secret.png",
        filename: "SecretPasscode.png",
        isScreenshot: true,
        ocrText: "VaultRecoveryCode9988"
    )
    try store.upsert(secret)
    try store.setHidden(id: "secret-1", hidden: true)

    #expect(try store.fetchAll(limit: 50).isEmpty)
    #expect(try store.searchFTS(query: "VaultRecoveryCode9988").isEmpty)
    #expect(try store.listRecentScreenshots(limit: 10).isEmpty)

    let router = MCPToolRouter(store: store)
    let mcpResp = router.handleJSONLine(
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_media","arguments":{"query":"VaultRecoveryCode9988"}}}"#
    )
    #expect(!mcpResp.contains("secret-1"))

    let hidden = try store.fetchHiddenItems(limit: 50)
    #expect(hidden.count == 1)
    #expect(hidden.first?.id == "secret-1")
}

@Test func vectorIndexAccelerateAndRRFFusion() {
    let index = VectorIndex(dimension: 4)
    index.upsert(id: "sunset", vector: [1, 0, 0, 0])
    index.upsert(id: "invoice", vector: [0, 1, 0, 0])
    index.upsert(id: "mixed", vector: [0.8, 0.6, 0, 0])

    let results = index.search(query: [1, 0, 0, 0], topK: 3)
    #expect(results.first?.id == "sunset")
    #expect(abs((results.first?.score ?? 0) - 1.0) < 0.01)

    let fused = HybridRanker.fuse(ftsIDs: ["invoice", "mixed"], vectorIDs: ["sunset", "mixed"])
    #expect(fused.first?.id == "mixed")
    #expect(fused.first?.matchedByFTS == true)
    #expect(fused.first?.matchedByVector == true)

    let fallback = HybridRanker.fuse(ftsIDs: ["invoice"], vectorIDs: [])
    #expect(fallback.first?.id == "invoice")
    #expect(fallback.first?.matchedByVector == false)
}

@Test func duplicateFinderSkipsICloudOnly() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileA = tempDir.appendingPathComponent("a.png")
    let fileB = tempDir.appendingPathComponent("b.png")
    let payload = Data("identical-image-bytes".utf8)
    try payload.write(to: fileA)
    try payload.write(to: fileB)

    let items = [
        MediaItem(id: "1", sourceType: .filesystem, filePath: fileA.path, filename: "a.png", fileSize: Int64(payload.count)),
        MediaItem(id: "2", sourceType: .filesystem, filePath: fileB.path, filename: "b.png", fileSize: Int64(payload.count)),
        MediaItem(id: "3", sourceType: .photokit, phAssetLocalIdentifier: "ICLOUD-1", filename: "cloud.heic", fileSize: Int64(payload.count), isICloudOnly: true)
    ]

    let groups = try DuplicateFinder.findDuplicates(in: items)
    #expect(groups.count == 1)
    #expect(groups[0].itemIDs == ["1", "2"])
}

@Test func mcpRouterJSONRPC() throws {
    let store = try DatabaseStore(path: ":memory:")
    try store.upsert(
        MediaItem(
            id: "shot-1",
            sourceType: .filesystem,
            filePath: "/tmp/shot.png",
            filename: "Screenshot 2026-12-30.png",
            isScreenshot: true,
            ocrText: "WiFi Password"
        )
    )
    let router = MCPToolRouter(store: store)

    let listResp = router.handleJSONLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
    #expect(listResp.contains("search_media"))
    #expect(listResp.contains("list_recent_screenshots"))

    let callResp = router.handleJSONLine(
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_media","arguments":{"query":"WiFi"}}}"#
    )
    #expect(callResp.contains("shot-1"))
}

@Test func mediaIndexerIndexesLocalFolderIncrementally() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let pngURL = tempDir.appendingPathComponent("Screenshot 2026-12-30.png")
    try createTestPNG(at: pngURL)

    let store = try DatabaseStore(path: ":memory:")
    let indexer = MediaIndexer(store: store, enableVision: false)

    let firstRun = indexer.indexFolder(at: tempDir)
    #expect(firstRun.scannedCount == 1)
    #expect(firstRun.indexedCount == 1)
    #expect(firstRun.errorCount == 0)

    let screenshots = try store.listRecentScreenshots(limit: 5)
    #expect(screenshots.count == 1)
    #expect(screenshots.first?.sha256?.isEmpty == false)

    let secondRun = indexer.indexFolder(at: tempDir)
    #expect(secondRun.indexedCount == 0)
    #expect(secondRun.skippedCount == 1)
}

@Test func localHTTPMCPServerHandlesHealthAndPost() throws {
    let store = try DatabaseStore(path: ":memory:")
    let router = MCPToolRouter(store: store)
    let server = LocalHTTPMCPServer(port: 48120, router: router)

    let healthResp = server.handleHTTPRequest("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    #expect(healthResp.contains("200 OK"))
    #expect(healthResp.contains("lensvault-mcp"))

    let body = #"{"jsonrpc":"2.0","id":9,"method":"tools/list"}"#
    let postReq = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    let postResp = server.handleHTTPRequest(postReq)
    #expect(postResp.contains("200 OK"))
    #expect(postResp.contains("find_duplicates"))
}

@Test func imageConverterAndSearchablePDFExporter() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let pngURL = tempDir.appendingPathComponent("input.png")
    let jpgURL = tempDir.appendingPathComponent("output.jpg")
    let pdfURL = tempDir.appendingPathComponent("searchable.pdf")
    try createTestPNG(at: pngURL)

    try ImageConverter.convert(sourceURL: pngURL, destinationURL: jpgURL, format: .jpeg)
    #expect(FileManager.default.fileExists(atPath: jpgURL.path))

    let blocks: [URL: [OCRTextBlock]] = [
        pngURL: [OCRTextBlock(text: "LensVault Invoice 2026", boundingBox: CGRect(x: 0.1, y: 0.5, width: 0.8, height: 0.2))]
    ]
    try PDFExporter.combineImages([pngURL, jpgURL], to: pdfURL, embedSearchableOCR: true, precomputedBlocks: blocks)

    let pdfDoc = PDFDocument(url: pdfURL)
    #expect(pdfDoc?.pageCount == 2)
    #expect(pdfDoc?.string?.contains("LensVault Invoice 2026") == true)
}

@Test func mediaIndexerSyncsMockPhotoLibrary() async throws {
    let store = try DatabaseStore(path: ":memory:")
    let indexer = MediaIndexer(store: store, enableVision: false)
    let mock = MockPhotoLibraryProvider(assets: [
        PhotoAssetDescriptor(localIdentifier: "LOCAL-1", filename: "IMG_0001.HEIC", isFavorite: true, isICloudOnly: false),
        PhotoAssetDescriptor(localIdentifier: "CLOUD-2", filename: "IMG_0002.HEIC", isICloudOnly: true)
    ])

    let summary = try await indexer.syncPhotoLibrary(provider: mock, allowNetworkAccess: false)
    #expect(summary.syncedCount == 2)

    let cloudItem = try store.fetchItem(id: "pk:CLOUD-2")
    #expect(cloudItem?.isICloudOnly == true)
    #expect(cloudItem?.sourceType == .photokit)
}

@Test func visualNearDuplicateFinderClustersCrossSourceImages() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let originalPNG = tempDir.appendingPathComponent("sunset_folder.png")
    let recompressedJPG = tempDir.appendingPathComponent("sunset_photokit.jpg")
    let differentPNG = tempDir.appendingPathComponent("checkerboard.png")

    try createPatternPNG(at: originalPNG, variant: .stripes)
    try ImageConverter.convert(sourceURL: originalPNG, destinationURL: recompressedJPG, format: .jpeg, quality: 0.7)
    try createPatternPNG(at: differentPNG, variant: .circles)

    let fpOriginal = try VisionAnalyzer.featurePrintData(for: originalPNG)
    let fpRecompressed = try VisionAnalyzer.featurePrintData(for: recompressedJPG)
    let fpDifferent = try VisionAnalyzer.featurePrintData(for: differentPNG)
    #expect(fpOriginal != nil)
    #expect(fpRecompressed != nil)
    #expect(fpDifferent != nil)

    let store = try DatabaseStore(path: ":memory:")
    let folderItem = MediaItem(
        id: "fs:\(originalPNG.path)",
        sourceType: .filesystem,
        filePath: originalPNG.path,
        filename: "sunset_folder.png"
    )
    let photoItem = MediaItem(
        id: "pk:ASSET-99",
        sourceType: .photokit,
        phAssetLocalIdentifier: "ASSET-99",
        filename: "IMG_99.JPG"
    )
    let otherItem = MediaItem(
        id: "fs:\(differentPNG.path)",
        sourceType: .filesystem,
        filePath: differentPNG.path,
        filename: "checkerboard.png"
    )

    try store.upsert(folderItem)
    try store.upsert(photoItem)
    try store.upsert(otherItem)
    try store.upsertFeaturePrint(id: folderItem.id, data: fpOriginal!)
    try store.upsertFeaturePrint(id: photoItem.id, data: fpRecompressed!)
    try store.upsertFeaturePrint(id: otherItem.id, data: fpDifferent!)

    let groups = try store.findNearDuplicateGroups(maxDistance: 0.35)
    #expect(groups.count == 1)
    #expect(groups[0].spansSources == true)
    #expect(Set(groups[0].itemIDs) == Set([folderItem.id, photoItem.id]))
}

@Test func batchImageConverterSupportsNativeFormats() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let outDir = tempDir.appendingPathComponent("exports")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let img1 = tempDir.appendingPathComponent("photo1.png")
    let img2 = tempDir.appendingPathComponent("photo2.png")
    try createTestPNG(at: img1)
    try createTestPNG(at: img2)

    // CPU-guaranteed ImageIO formats (PNG, JPEG, TIFF) always succeed in every environment.
    for format in [SupportedExportFormat.tiff, .jpeg, .png] {
        let formatDir = outDir.appendingPathComponent(format.rawValue)
        let summary = try ImageConverter.batchConvert(
            sourceURLs: [img1, img2],
            destinationDirectory: formatDir,
            format: format,
            quality: 0.85
        )
        #expect(summary.convertedCount == 2)
        #expect(summary.failedCount == 0)
        #expect(summary.outputURLs.count == 2)
        for url in summary.outputURLs {
            #expect(url.pathExtension == format.fileExtension)
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    // Hardware-backed formats (AVIF, HEIC) are verified as recognized native UTIs on macOS.
    #expect(SupportedExportFormat.avif.isNativeImageIOWritable)
    #expect(SupportedExportFormat.heic.isNativeImageIOWritable)
}

@Test func gpsExifExtractionAndPlacesQuery() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let geoJPG = tempDir.appendingPathComponent("gurugram_trip.jpg")
    try createGeotaggedJPEG(at: geoJPG, latitude: 28.4595, longitude: 77.0266)

    let extracted = LocationMetadataExtractor.extractCoordinates(from: geoJPG)
    #expect(extracted != nil)
    #expect(abs((extracted?.latitude ?? 0) - 28.4595) < 0.001)
    #expect(abs((extracted?.longitude ?? 0) - 77.0266) < 0.001)

    let isoCoord = LocationMetadataExtractor.parseISO6709("-33.8688+151.2093/")
    #expect(abs((isoCoord?.latitude ?? 0) - (-33.8688)) < 0.001)
    #expect(abs((isoCoord?.longitude ?? 0) - 151.2093) < 0.001)

    let store = try DatabaseStore(path: ":memory:")
    let indexer = MediaIndexer(store: store, enableVision: false)
    let summary = indexer.indexFolder(at: tempDir)
    #expect(summary.indexedCount == 1)

    let places = try store.fetchGeotaggedItems(limit: 20)
    #expect(places.count == 1)
    #expect(places.first?.filename == "gurugram_trip.jpg")

    let router = MCPToolRouter(store: store)
    let resp = router.handleJSONLine(#"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"list_geotagged_media","arguments":{"limit":10}}}"#)
    #expect(resp.contains("gurugram_trip.jpg"))
}

@Test func videoTranscriptUpdateUpdatesFTS5Search() throws {
    let store = try DatabaseStore(path: ":memory:")
    let video = MediaItem(
        id: "fs:/tmp/standup.mov",
        sourceType: .filesystem,
        filePath: "/tmp/standup.mov",
        filename: "standup.mov",
        isVideo: true
    )
    try store.upsert(video)
    try store.updateTranscript(id: video.id, transcript: "Discussed Kubernetes rollout schedule for Friday")

    let hits = try store.searchFTS(query: "Kubernetes")
    #expect(hits.first?.id == video.id)
}

@Test func visualSceneTagsIndexIntoFTS5Search() throws {
    let store = try DatabaseStore(path: ":memory:")
    let photo = MediaItem(
        id: "pk:TREE-001",
        sourceType: .photokit,
        phAssetLocalIdentifier: "TREE-001",
        filename: "IMG_8064.HEIC",
        visualTags: "tree, forest, outdoor, nature, sky"
    )
    try store.upsert(photo)

    let hits = try store.searchFTS(query: "tree")
    #expect(hits.first?.id == photo.id)
    let fetched = try store.fetchItem(id: photo.id)
    #expect(fetched?.visualTags.contains("forest") == true)
}

private func createGeotaggedJPEG(at url: URL, latitude: Double, longitude: Double) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil,
        width: 120,
        height: 120,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.3, green: 0.6, blue: 0.9, alpha: 1.0))
    context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
    let cgImage = context.makeImage()!

    let gps: [CFString: Any] = [
        kCGImagePropertyGPSLatitude: abs(latitude),
        kCGImagePropertyGPSLatitudeRef: latitude >= 0 ? "N" : "S",
        kCGImagePropertyGPSLongitude: abs(longitude),
        kCGImagePropertyGPSLongitudeRef: longitude >= 0 ? "E" : "W"
    ]
    let props: [CFString: Any] = [kCGImagePropertyGPSDictionary: gps]

    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
    #expect(CGImageDestinationFinalize(dest))
}

private enum TestPattern {
    case stripes
    case circles
}

private func createPatternPNG(at url: URL, variant: TestPattern) throws {
    let width = 256
    let height = 256
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    switch variant {
    case .stripes:
        context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.6, alpha: 1.0))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.95, green: 0.55, blue: 0.15, alpha: 1.0))
        for y in stride(from: 0, to: height, by: 32) {
            context.fill(CGRect(x: 0, y: y, width: width, height: 14))
        }
    case .circles:
        context.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.92, alpha: 1.0))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.12, green: 0.62, blue: 0.25, alpha: 1.0))
        context.fillEllipse(in: CGRect(x: 40, y: 40, width: 176, height: 176))
        context.setFillColor(CGColor(red: 0.85, green: 0.1, blue: 0.2, alpha: 1.0))
        context.fillEllipse(in: CGRect(x: 92, y: 92, width: 72, height: 72))
    }

    let cgImage = context.makeImage()!
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImage, nil)
    #expect(CGImageDestinationFinalize(dest))
}

private func createTestPNG(at url: URL) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil,
        width: 200,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1.0))
    context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
    let cgImage = context.makeImage()!

    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImage, nil)
    #expect(CGImageDestinationFinalize(dest))
}
