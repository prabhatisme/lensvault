import AppKit
import AVKit
import Carbon
import ImageIO
import LensVaultCore
import LocalAuthentication
import MapKit
import Photos
import SwiftUI
import UniformTypeIdentifiers

enum SidebarFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case screenshots = "Screenshots"
    case downloads = "Downloads"
    case videos = "Videos"
    case favorites = "Favorites"
    case places = "Places"
    case duplicates = "Duplicates"
    case watchedFolders = "Watched Folders"
    case hidden = "Hidden"

    var id: String { rawValue }
}

enum ViewMode: String, CaseIterable, Identifiable {
    case grid = "Grid"
    case list = "List"

    var id: String { rawValue }
}

final class ThumbnailLoader {
    static let shared = ThumbnailLoader()
    private let cache = NSCache<NSString, NSImage>()
    private let queue = DispatchQueue(label: "io.lensvault.thumbnails", qos: .userInitiated, attributes: .concurrent)

    private init() {
        cache.countLimit = 400
    }

    func loadThumbnail(for item: MediaItem, maxPixelSize: Int = 320, completion: @escaping @Sendable (NSImage?) -> Void) {
        let key = "\(item.id):\(maxPixelSize)" as NSString
        if let cached = cache.object(forKey: key) {
            completion(cached)
            return
        }

        queue.async { [weak self] in
            let image = Self.loadImageSync(for: item, maxPixelSize: maxPixelSize)
            if let image {
                self?.cache.setObject(image, forKey: key)
            }
            DispatchQueue.main.async {
                completion(image)
            }
        }
    }

    static func loadImageSync(for item: MediaItem, maxPixelSize: Int) -> NSImage? {
        switch item.sourceType {
        case .filesystem:
            guard let path = item.filePath else { return nil }
            let url = URL(fileURLWithPath: path)
            if maxPixelSize <= 0 {
                return NSImage(contentsOf: url)
            }
            return makeLocalThumbnail(url: url, maxPixelSize: maxPixelSize)
        case .photokit:
            guard let phID = item.phAssetLocalIdentifier else { return nil }
            return makePhotoKitThumbnail(localIdentifier: phID, maxPixelSize: max(320, maxPixelSize))
        }
    }

    static func loadCGImageSync(for item: MediaItem, maxPixelSize: Int = 4096) -> CGImage? {
        switch item.sourceType {
        case .filesystem:
            guard let path = item.filePath else { return nil }
            let url = URL(fileURLWithPath: path)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        case .photokit:
            guard let nsImage = loadImageSync(for: item, maxPixelSize: maxPixelSize) else { return nil }
            var rect = NSRect(origin: .zero, size: nsImage.size)
            return nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
    }

    private static func makeLocalThumbnail(url: URL, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private static func makePhotoKitThumbnail(localIdentifier: String, maxPixelSize: Int) -> NSImage? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetched.firstObject else { return nil }

        let targetSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        // Try highQualityFormat first; fall back to fastFormat (and smaller size) for iCloud-optimized assets
        // so local previews never render blank while keeping isNetworkAccessAllowed = false.
        let attempts: [(CGSize, PHImageRequestOptionsDeliveryMode)] = [
            (targetSize, .highQualityFormat),
            (targetSize, .fastFormat),
            (CGSize(width: 400, height: 400), .fastFormat)
        ]

        for (size, mode) in attempts {
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.isNetworkAccessAllowed = false
            options.deliveryMode = mode
            options.resizeMode = .fast

            var result: NSImage?
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: size,
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                if let image {
                    result = image
                }
            }
            if let result {
                return result
            }
        }
        return nil
    }
}

@MainActor
final class LensVaultViewModel: ObservableObject {
    @Published var selectedFilter: SidebarFilter = .all {
        didSet {
            if oldValue == .hidden && selectedFilter != .hidden {
                isHiddenUnlocked = false
            }
            reloadItems()
        }
    }
    @Published var viewMode: ViewMode = .grid
    @Published var searchQuery: String = ""
    @Published var items: [MediaItem] = []
    @Published var geotaggedItems: [MediaItem] = []
    @Published var selectedItemIDs: Set<String> = []
    @Published var quickSearchSelectedIndex: Int = 0
    @Published var isHiddenUnlocked: Bool = false
    @Published var isTranscribing: Bool = false
    @Published var previewItem: MediaItem?
    @Published var duplicateGroups: [DuplicateGroup] = []
    @Published var nearDuplicateGroups: [NearDuplicateGroup] = []
    @Published var duplicateItemsByID: [String: MediaItem] = [:]
    @Published var duplicateThreshold: Double = 0.35
    @Published var showBatchConvertSheet: Bool = false
    @Published var batchConvertFormat: SupportedExportFormat = .avif
    @Published var batchConvertQuality: Double = 0.85
    @Published var watchedFolders: [String] = []
    @Published var isIndexing: Bool = false
    @Published var httpMCPEnabled: Bool = false {
        didSet { syncHTTPMCPServer() }
    }
    @Published var httpMCPPort: Int = 48120
    @Published var statusMessage: String = "Ready — built-in macOS Vision OCR + 1,300+ scene tags active (zero downloads)."

    private var store: DatabaseStore?
    private var httpServer: LocalHTTPMCPServer?
    private var fsWatcher: FSEventsWatcher?

    init() {
        do {
            self.store = try DatabaseStore(path: DatabaseStore.defaultDatabaseURL.path)
            reloadItems()
        } catch {
            self.statusMessage = "DB init error: \(error.localizedDescription)"
        }
    }

    func unlockHiddenAlbum() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            statusMessage = "Touch ID / Mac authentication unavailable: \(error?.localizedDescription ?? "unknown")"
            return
        }

        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: "Unlock LensVault Hidden Album"
        ) { [weak self] success, authError in
            DispatchQueue.main.async {
                guard let self else { return }
                if success {
                    self.isHiddenUnlocked = true
                    self.statusMessage = "Hidden Album unlocked."
                    self.reloadItems()
                } else {
                    self.isHiddenUnlocked = false
                    self.statusMessage = "Unlock cancelled: \(authError?.localizedDescription ?? "authentication failed")"
                }
            }
        }
    }

    func setItemHidden(_ item: MediaItem, hidden: Bool) {
        guard let store else { return }
        do {
            try store.setHidden(id: item.id, hidden: hidden)
            selectedItemIDs.remove(item.id)
            statusMessage = hidden ? "Moved \(item.filename) to Hidden Album." : "Restored \(item.filename) from Hidden Album."
            reloadItems()
        } catch {
            statusMessage = "Failed to update hidden state: \(error.localizedDescription)"
        }
    }

    func transcribeVideo(_ item: MediaItem) {
        guard let store else { return }
        guard item.isVideo, let path = item.filePath else {
            statusMessage = "On-device video transcription requires a local video file."
            return
        }
        let videoURL = URL(fileURLWithPath: path)
        let dbPath = store.path
        let itemID = item.id
        let filename = item.filename

        isTranscribing = true
        statusMessage = "Transcribing audio on-device for \(filename)..."

        Task {
            do {
                let transcript = try await SpeechTranscriber.transcribeVideo(at: videoURL)
                let bgStore = try DatabaseStore(path: dbPath)
                try bgStore.updateTranscript(id: itemID, transcript: transcript)
                isTranscribing = false
                statusMessage = transcript.isEmpty
                    ? "No spoken words detected in \(filename)."
                    : "Transcribed \(filename) on-device (\(transcript.count) chars indexed)."
                reloadItems()
                if previewItem?.id == itemID, let updated = try? store.fetchItem(id: itemID) {
                    previewItem = updated
                }
            } catch {
                isTranscribing = false
                statusMessage = "Transcription failed: \(error.localizedDescription)"
            }
        }
    }

    func copyImageToPasteboard(_ item: MediaItem) -> Bool {
        guard let image = ThumbnailLoader.loadImageSync(for: item, maxPixelSize: 2048) else {
            statusMessage = "Could not load local image for \(item.filename)."
            return false
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        statusMessage = "Copied image \(item.filename) to clipboard."
        return true
    }

    func copyOCRTextToPasteboard(_ item: MediaItem) -> Bool {
        let text = item.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            statusMessage = "No OCR text found on \(item.filename)."
            return false
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusMessage = "Copied OCR text from \(item.filename) to clipboard."
        return true
    }

    func copyTranscriptToPasteboard(_ item: MediaItem) -> Bool {
        let text = item.transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            statusMessage = "No video transcript found on \(item.filename)."
            return false
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusMessage = "Copied transcript from \(item.filename) to clipboard."
        return true
    }

    func moveQuickSearchSelection(delta: Int) {
        guard !items.isEmpty else {
            quickSearchSelectedIndex = 0
            return
        }
        let next = max(0, min(items.count - 1, quickSearchSelectedIndex + delta))
        quickSearchSelectedIndex = next
    }

    var quickSearchSelectedItem: MediaItem? {
        guard items.indices.contains(quickSearchSelectedIndex) else { return items.first }
        return items[quickSearchSelectedIndex]
    }

    func addWatchedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Watch Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        if !watchedFolders.contains(url.path) {
            watchedFolders.append(url.path)
        }
        startWatchingFolders()
        reindexWatchedFolders()
    }

    func syncApplePhotos() {
        guard let store else { return }
        isIndexing = true
        statusMessage = "Syncing Apple Photos metadata & GPS..."

        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard status == .authorized || status == .limited else {
                isIndexing = false
                statusMessage = "Apple Photos access not granted."
                return
            }

            let dbPath = store.path
            do {
                let summary = try await Task.detached(priority: .userInitiated) {
                    let bgStore = try DatabaseStore(path: dbPath)
                    let indexer = MediaIndexer(store: bgStore, enableVision: true)
                    return try await indexer.syncPhotoLibrary(
                        provider: SystemPhotoLibraryProvider(),
                        allowNetworkAccess: false,
                        onMetadataSynced: { count in
                            DispatchQueue.main.async {
                                self.statusMessage = "Loaded \(count) Apple Photos — running on-device Vision OCR & scene tags..."
                                self.reloadItems()
                            }
                        },
                        onVisionProgress: { done, total in
                            DispatchQueue.main.async {
                                self.statusMessage = "Vision AI tagging & OCR: \(done) / \(total)..."
                                if done % 15 == 0 || done == total {
                                    self.reloadItems()
                                }
                            }
                        }
                    )
                }.value
                isIndexing = false
                statusMessage = "Synced \(summary.syncedCount) Apple Photos (\(summary.ocrProcessedCount) Vision-tagged & OCR-indexed locally)."
                reloadItems()
            } catch {
                isIndexing = false
                statusMessage = "Apple Photos sync error: \(error.localizedDescription)"
            }
        }
    }

    func reindexWatchedFolders() {
        guard let store, !watchedFolders.isEmpty else {
            statusMessage = "Add a folder to start zero-import indexing."
            return
        }
        let folders = watchedFolders
        isIndexing = true
        statusMessage = "Indexing \(folders.count) folder(s) with Vision OCR & scene tags..."

        let dbPath = store.path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var totalIndexed = 0
            var totalSkipped = 0
            var totalErrors = 0

            if let bgStore = try? DatabaseStore(path: dbPath) {
                let indexer = MediaIndexer(store: bgStore, enableVision: true)
                for path in folders {
                    let summary = indexer.indexFolder(at: URL(fileURLWithPath: path))
                    totalIndexed += summary.indexedCount
                    totalSkipped += summary.skippedCount
                    totalErrors += summary.errorCount
                }
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isIndexing = false
                self.statusMessage = "Indexed \(totalIndexed) new/updated, \(totalSkipped) unchanged, \(totalErrors) errors."
                self.reloadItems()
            }
        }
    }

    func toggleSelection(for item: MediaItem, multiSelect: Bool) {
        if multiSelect {
            if selectedItemIDs.contains(item.id) {
                selectedItemIDs.remove(item.id)
            } else {
                selectedItemIDs.insert(item.id)
            }
        } else {
            selectedItemIDs = [item.id]
        }
    }

    func convertItem(_ item: MediaItem, to format: SupportedExportFormat) {
        guard !item.isVideo else {
            statusMessage = "Image conversion is only available for photos and screenshots."
            return
        }
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [format.utType]
        let baseName = URL(fileURLWithPath: item.filename).deletingPathExtension().lastPathComponent
        savePanel.nameFieldStringValue = "\(baseName).\(format.fileExtension)"
        guard savePanel.runModal() == .OK, let destURL = savePanel.url else { return }

        do {
            if let path = item.filePath {
                try ImageConverter.convert(sourceURL: URL(fileURLWithPath: path), destinationURL: destURL, format: format)
            } else if let cgImage = ThumbnailLoader.loadCGImageSync(for: item) {
                try ImageConverter.convert(cgImage: cgImage, destinationURL: destURL, format: format)
            } else {
                statusMessage = "Could not load local image data for \(item.filename)."
                return
            }
            statusMessage = "Converted \(item.filename) to \(destURL.lastPathComponent)."
        } catch {
            statusMessage = "Conversion failed: \(error.localizedDescription)"
        }
    }

    func batchConvertSelected(to format: SupportedExportFormat, quality: Double) {
        let targets = items.filter { selectedItemIDs.contains($0.id) && !$0.isVideo }
        guard !targets.isEmpty else {
            statusMessage = "Select one or more photos or screenshots to batch convert."
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Export \(format.displayName) Here"
        guard panel.runModal() == .OK, let destDir = panel.url else { return }

        var converted = 0
        var failed = 0
        for item in targets {
            let baseName = URL(fileURLWithPath: item.filename).deletingPathExtension().lastPathComponent
            let destURL = ImageConverter.uniqueDestinationURL(
                in: destDir,
                baseName: baseName,
                extension: format.fileExtension
            )
            do {
                if let path = item.filePath {
                    try ImageConverter.convert(
                        sourceURL: URL(fileURLWithPath: path),
                        destinationURL: destURL,
                        format: format,
                        quality: quality
                    )
                    converted += 1
                } else if let cgImage = ThumbnailLoader.loadCGImageSync(for: item) {
                    try ImageConverter.convert(
                        cgImage: cgImage,
                        destinationURL: destURL,
                        format: format,
                        quality: quality
                    )
                    converted += 1
                } else {
                    failed += 1
                }
            } catch {
                failed += 1
            }
        }

        showBatchConvertSheet = false
        statusMessage = "Batch converted \(converted) image(s) to \(format.displayName) (\(failed) failed) in \(destDir.lastPathComponent)."
    }

    func exportSelectedToPDF() {
        let selectedItems = items.filter { selectedItemIDs.contains($0.id) }
        let localURLs = selectedItems.compactMap { item -> URL? in
            guard !item.isVideo, let path = item.filePath else { return nil }
            return URL(fileURLWithPath: path)
        }
        guard !localURLs.isEmpty else {
            statusMessage = "Select one or more local images to export as searchable PDF."
            return
        }

        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.pdf]
        savePanel.nameFieldStringValue = "LensVault-Searchable.pdf"
        guard savePanel.runModal() == .OK, let destURL = savePanel.url else { return }

        do {
            try PDFExporter.combineImages(localURLs, to: destURL, embedSearchableOCR: true)
            statusMessage = "Exported \(localURLs.count) image(s) to searchable PDF \(destURL.lastPathComponent)."
        } catch {
            statusMessage = "PDF export failed: \(error.localizedDescription)"
        }
    }

    func revealInFinder(_ item: MediaItem) {
        guard let path = item.filePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func rescanDuplicates() {
        guard let store else { return }
        do {
            duplicateGroups = try store.findDuplicateGroups()
            nearDuplicateGroups = try store.findNearDuplicateGroups(maxDistance: Float(duplicateThreshold))
            var lookup: [String: MediaItem] = [:]
            let allIDs = Set(duplicateGroups.flatMap(\.itemIDs) + nearDuplicateGroups.flatMap(\.itemIDs))
            for id in allIDs {
                if let item = try store.fetchItem(id: id) {
                    lookup[id] = item
                }
            }
            duplicateItemsByID = lookup
            statusMessage = "Found \(nearDuplicateGroups.count) visual near-duplicate group(s) and \(duplicateGroups.count) exact duplicate group(s)."
        } catch {
            statusMessage = "Duplicate scan error: \(error.localizedDescription)"
        }
    }

    private func startWatchingFolders() {
        guard !watchedFolders.isEmpty else { return }
        if fsWatcher == nil {
            fsWatcher = FSEventsWatcher { [weak self] _ in
                DispatchQueue.main.async {
                    self?.reindexWatchedFolders()
                }
            }
        }
        fsWatcher?.start(paths: watchedFolders)
    }

    func reloadItems() {
        guard let store else { return }
        do {
            if selectedFilter == .hidden {
                guard isHiddenUnlocked else {
                    items = []
                    return
                }
                items = try store.fetchHiddenItems(limit: 300)
                quickSearchSelectedIndex = 0
                return
            }

            if selectedFilter == .places {
                geotaggedItems = try store.fetchGeotaggedItems(limit: 500)
                items = geotaggedItems
                quickSearchSelectedIndex = 0
                return
            }

            if selectedFilter == .duplicates {
                rescanDuplicates()
            } else {
                duplicateGroups = []
                nearDuplicateGroups = []
            }

            let baseItems: [MediaItem]
            if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                baseItems = try store.fetchAll(limit: 300, includeHidden: false)
            } else {
                let hits = try store.searchFTS(query: searchQuery, limit: 150, includeHidden: false)
                baseItems = try hits.compactMap { try store.fetchItem(id: $0.id) }
            }

            switch selectedFilter {
            case .all:
                items = baseItems
            case .screenshots:
                items = baseItems.filter(\.isScreenshot)
            case .downloads:
                items = baseItems.filter { ($0.filePath ?? "").localizedCaseInsensitiveContains("/Downloads/") }
            case .videos:
                items = baseItems.filter(\.isVideo)
            case .favorites:
                items = baseItems.filter(\.isFavorite)
            case .places:
                items = geotaggedItems
            case .duplicates:
                let dupIDs = Set(duplicateGroups.flatMap(\.itemIDs) + nearDuplicateGroups.flatMap(\.itemIDs))
                items = baseItems.filter { dupIDs.contains($0.id) }
            case .watchedFolders:
                items = baseItems.filter { $0.sourceType == .filesystem }
            case .hidden:
                items = []
            }
            quickSearchSelectedIndex = 0
        } catch {
            statusMessage = "Search error: \(error.localizedDescription)"
        }
    }

    private func syncHTTPMCPServer() {
        guard let store else { return }
        if httpMCPEnabled {
            do {
                let router = MCPToolRouter(store: store)
                let server = LocalHTTPMCPServer(port: UInt16(httpMCPPort), router: router)
                try server.start()
                self.httpServer = server
                statusMessage = "Local HTTP MCP running on \(localHTTPEndpoint)"
            } catch {
                httpMCPEnabled = false
                statusMessage = "Failed to start HTTP MCP: \(error.localizedDescription)"
            }
        } else {
            httpServer?.stop()
            httpServer = nil
            statusMessage = "Local HTTP MCP stopped."
        }
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusMessage = "Copied MCP config snippet to clipboard."
    }

    var localHTTPEndpoint: String {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = httpMCPPort
        components.path = "/mcp"
        return components.string ?? "127.0.0.1:\(httpMCPPort)/mcp"
    }

    var stdioConfigSnippet: String {
        """
        {
          "mcpServers": {
            "lensvault": {
              "command": "/path/to/lensvault/scripts/run-mcp.sh",
              "args": []
            }
          }
        }
        """
    }

    var httpConfigSnippet: String {
        """
        {
          "mcpServers": {
            "lensvault-http": {
              "url": "\(localHTTPEndpoint)"
            }
          }
        }
        """
    }
}

/// Non-activating NSPanel overlay for global Quick Search (Cmd+Shift+Space) with keyboard nav & Return-to-Copy.
@MainActor
final class QuickSearchPanelController {
    private var panel: NSPanel?
    private var keyMonitor: Any?

    func toggle(viewModel: LensVaultViewModel) {
        if let panel, panel.isVisible {
            close()
            return
        }

        let panel = self.panel ?? makePanel(viewModel: viewModel)
        self.panel = panel
        viewModel.quickSearchSelectedIndex = 0
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor(viewModel: viewModel)
    }

    func close() {
        panel?.orderOut(nil)
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func installKeyMonitor(viewModel: LensVaultViewModel) {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak viewModel] event in
            guard let self, let viewModel, self.panel?.isVisible == true else { return event }
            switch event.keyCode {
            case 125: // Down arrow
                viewModel.moveQuickSearchSelection(delta: 1)
                return nil
            case 126: // Up arrow
                viewModel.moveQuickSearchSelection(delta: -1)
                return nil
            case 36: // Return
                if let item = viewModel.quickSearchSelectedItem {
                    if event.modifierFlags.contains(.command) {
                        _ = viewModel.copyOCRTextToPasteboard(item)
                    } else {
                        _ = viewModel.copyImageToPasteboard(item)
                    }
                    self.close()
                    return nil
                }
                return event
            case 53: // Escape
                self.close()
                return nil
            default:
                return event
            }
        }
    }

    private func makePanel(viewModel: LensVaultViewModel) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 440),
            styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.contentView = NSHostingView(rootView: QuickSearchView(viewModel: viewModel, onClose: { [weak self] in
            self?.close()
        }))
        return panel
    }
}

/// Registers Cmd+Shift+Space via Carbon RegisterEventHotKey (no Accessibility permissions needed).
final class GlobalHotKeyManager {
    private var hotKeyRef: EventHotKeyRef?

    func register(handler: @escaping () -> Void) {
        let hotKeyID = EventHotKeyID(signature: OSType(0x4C564C54), id: 1) // 'LVLT'
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let boxed = Unmanaged.passRetained(Box(handler)).toOpaque()

        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let box = Unmanaged<Box>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async { box.callback() }
                return noErr
            },
            1,
            &eventType,
            boxed,
            nil
        )

        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(cmdKey | shiftKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    private final class Box {
        let callback: () -> Void
        init(_ callback: @escaping () -> Void) { self.callback = callback }
    }
}

@MainActor
final class ThumbnailBox: ObservableObject {
    @Published var image: NSImage?
}

struct ThumbnailImageView: View {
    let item: MediaItem
    let maxPixelSize: Int
    var contentMode: ContentMode = .fill
    @StateObject private var box = ThumbnailBox()

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color.secondary.opacity(0.14))
            .overlay {
                if let image = box.image {
                    if contentMode == .fit {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                } else {
                    Image(systemName: item.isVideo ? "video.fill" : "photo")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .task(id: item.id) {
                box.image = nil
                let target = box
                let expectedID = item.id
                ThumbnailLoader.shared.loadThumbnail(for: item, maxPixelSize: maxPixelSize) { loaded in
                    Task { @MainActor in
                        if expectedID == item.id {
                            target.image = loaded
                        }
                    }
                }
            }
    }
}

@MainActor
final class VideoPlayerBox: ObservableObject {
    @Published var player: AVPlayer?
    @Published var isLoading: Bool = true
    @Published var unavailableReason: String?
    @Published var canStreamFromICloud: Bool = false
    @Published var downloadProgress: Double?
    private var activeRequestID: PHImageRequestID = PHInvalidImageRequestID

    func load(for item: MediaItem, allowNetworkAccess: Bool = false) {
        stop()
        isLoading = true
        unavailableReason = nil
        canStreamFromICloud = false
        downloadProgress = allowNetworkAccess ? 0.0 : nil

        if let path = item.filePath {
            let avPlayer = AVPlayer(url: URL(fileURLWithPath: path))
            self.player = avPlayer
            self.isLoading = false
            avPlayer.play()
            return
        }

        guard item.sourceType == .photokit, let phID = item.phAssetLocalIdentifier else {
            isLoading = false
            unavailableReason = "Local video file is unavailable."
            return
        }

        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [phID], options: nil)
        guard let asset = fetched.firstObject else {
            isLoading = false
            unavailableReason = "Apple Photos video asset could not be found."
            return
        }

        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = allowNetworkAccess
        options.deliveryMode = .automatic
        if allowNetworkAccess {
            options.progressHandler = { [weak self] progress, _, _, _ in
                DispatchQueue.main.async {
                    self?.downloadProgress = progress
                }
            }
        }

        activeRequestID = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { [weak self] playerItem, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.activeRequestID = PHInvalidImageRequestID
                self.isLoading = false
                self.downloadProgress = nil
                if let playerItem {
                    let avPlayer = AVPlayer(playerItem: playerItem)
                    self.player = avPlayer
                    avPlayer.play()
                } else if !allowNetworkAccess {
                    self.canStreamFromICloud = true
                    self.unavailableReason = "Video is stored in iCloud (Optimize Mac Storage). Background indexing stays local-only."
                } else {
                    self.canStreamFromICloud = true
                    self.unavailableReason = "Could not stream video from iCloud. Check your internet connection or Photos app."
                }
            }
        }
    }

    func stop() {
        if activeRequestID != PHInvalidImageRequestID {
            PHImageManager.default().cancelImageRequest(activeRequestID)
            activeRequestID = PHInvalidImageRequestID
        }
        player?.pause()
        player = nil
    }
}

struct VideoPreviewPlayerView: View {
    let item: MediaItem
    @StateObject private var box = VideoPlayerBox()

    var body: some View {
        ZStack {
            if let player = box.player {
                VideoPlayer(player: player)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                ThumbnailImageView(item: item, maxPixelSize: 1024, contentMode: .fit)
                if box.isLoading {
                    VStack(spacing: 8) {
                        if let progress = box.downloadProgress {
                            ProgressView(value: progress)
                                .frame(width: 180)
                            Text("Streaming from iCloud... \(Int((progress * 100).rounded()))%")
                                .font(.caption)
                        } else {
                            ProgressView("Loading local video...")
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                } else if let reason = box.unavailableReason {
                    VStack(spacing: 8) {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.title2)
                        Text(reason)
                            .font(.caption)
                            .multilineTextAlignment(.center)
                        if box.canStreamFromICloud {
                            Button("Play from iCloud") {
                                box.load(for: item, allowNetworkAccess: true)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding()
                }
            }
        }
        .task(id: item.id) {
            box.load(for: item, allowNetworkAccess: false)
        }
        .onDisappear {
            box.stop()
        }
    }
}

struct MediaGridCard: View {
    let item: MediaItem
    let isSelected: Bool
    let onTap: () -> Void
    let onDoubleTap: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                ThumbnailImageView(item: item, maxPixelSize: 320, contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .frame(height: 130)

                if item.isVideo {
                    Image(systemName: "play.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.65), in: Circle())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(6)
                }

                HStack(spacing: 4) {
                    if item.hasLocation {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.caption2)
                            .padding(4)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    if item.hasFaces {
                        Image(systemName: "face.smiling")
                            .font(.caption2)
                            .padding(4)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    if item.isICloudOnly {
                        Image(systemName: "icloud")
                            .font(.caption2)
                            .padding(4)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
                .padding(6)
            }
            .frame(height: 130)
            .clipped()

            Text(item.filename)
                .font(.caption)
                .fontWeight(.medium)
                .lineLimit(1)

            if !item.visualTags.isEmpty {
                Text(item.visualTags)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if !item.ocrText.isEmpty {
                Text(item.ocrText.replacingOccurrences(of: "\n", with: " "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if !item.transcriptText.isEmpty {
                Text(item.transcriptText.replacingOccurrences(of: "\n", with: " "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text(item.sourceType.rawValue)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onDoubleTap() }
        .onTapGesture(count: 1) { onTap() }
    }
}

struct PlacesMapWorkspaceView: View {
    @ObservedObject var viewModel: LensVaultViewModel

    var body: some View {
        if viewModel.geotaggedItems.isEmpty {
            ContentUnavailableView(
                "No Geotagged Photos Yet",
                systemImage: "map",
                description: Text("Sync Apple Photos or index folders with EXIF GPS metadata to explore your photos on the map.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Map {
                    ForEach(viewModel.geotaggedItems) { item in
                        if let lat = item.latitude, let lon = item.longitude {
                            Annotation(item.filename, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)) {
                                Button {
                                    viewModel.previewItem = item
                                } label: {
                                    ThumbnailImageView(item: item, maxPixelSize: 80, contentMode: .fill)
                                        .frame(width: 38, height: 38)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .stroke(Color.white, lineWidth: 2)
                                        )
                                        .shadow(radius: 3)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .mapStyle(.standard)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .cornerRadius(10)

                Text("\(viewModel.geotaggedItems.count) geotagged item(s) — click any pin to preview")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct BatchConvertSheetView: View {
    @ObservedObject var viewModel: LensVaultViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Batch Convert Selected Images")
                .font(.headline)

            Text("\(viewModel.selectedItemIDs.count) item(s) selected (supports local folders and local Apple Photos).")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Target Format", selection: $viewModel.batchConvertFormat) {
                ForEach(SupportedExportFormat.allCases) { format in
                    let label = format.isAvailableOnSystem ? format.displayName : "\(format.displayName) (needs cwebp)"
                    Text(label).tag(format)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                Text("Quality: \(Int((viewModel.batchConvertQuality * 100).rounded()))%")
                    .font(.caption)
                Slider(value: $viewModel.batchConvertQuality, in: 0.3...1.0, step: 0.05)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    viewModel.showBatchConvertSheet = false
                }
                Button("Choose Folder & Convert") {
                    viewModel.batchConvertSelected(
                        to: viewModel.batchConvertFormat,
                        quality: viewModel.batchConvertQuality
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.batchConvertFormat.isAvailableOnSystem)
            }
        }
        .padding()
        .frame(width: 480)
    }
}

struct DuplicatesWorkspaceView: View {
    @ObservedObject var viewModel: LensVaultViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Visual Similarity Threshold: \(String(format: "%.2f", viewModel.duplicateThreshold))")
                    .font(.caption)
                Slider(value: $viewModel.duplicateThreshold, in: 0.15...0.55, step: 0.05)
                    .frame(width: 180)
                Button("Rescan") {
                    viewModel.rescanDuplicates()
                }
                Spacer()
                Text("\(viewModel.nearDuplicateGroups.count) visual • \(viewModel.duplicateGroups.count) exact")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if viewModel.nearDuplicateGroups.isEmpty && viewModel.duplicateGroups.isEmpty {
                ContentUnavailableView(
                    "No Exact or Visual Duplicates Found",
                    systemImage: "sparkles.rectangle.stack",
                    description: Text("Sync Apple Photos or index watched folders to generate Vision feature prints and compare across sources.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !viewModel.nearDuplicateGroups.isEmpty {
                            Text("Visual Near-Duplicates (Apple Photos + Folders)")
                                .font(.headline)
                            ForEach(viewModel.nearDuplicateGroups) { group in
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("\(group.itemIDs.count) similar images • distance ≤ \(String(format: "%.2f", group.maxDistance))")
                                            .font(.subheadline)
                                            .fontWeight(.semibold)
                                        if group.spansSources {
                                            Text("Apple Photos + Folder")
                                                .font(.caption2)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 2)
                                                .background(Color.accentColor.opacity(0.2), in: Capsule())
                                        }
                                        Spacer()
                                    }
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 10) {
                                            ForEach(group.itemIDs, id: \.self) { id in
                                                if let item = viewModel.duplicateItemsByID[id] {
                                                    MediaGridCard(
                                                        item: item,
                                                        isSelected: viewModel.selectedItemIDs.contains(item.id),
                                                        onTap: {
                                                            let isCmd = NSEvent.modifierFlags.contains(.command)
                                                            viewModel.toggleSelection(for: item, multiSelect: isCmd)
                                                        },
                                                        onDoubleTap: {
                                                            viewModel.previewItem = item
                                                        }
                                                    )
                                                    .frame(width: 170)
                                                }
                                            }
                                        }
                                    }
                                }
                                .padding(10)
                                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                            }
                        }

                        if !viewModel.duplicateGroups.isEmpty {
                            Text("Exact Byte Duplicates (SHA-256)")
                                .font(.headline)
                            ForEach(viewModel.duplicateGroups) { group in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("\(group.itemIDs.count) identical files • \(ByteCountFormatter.string(fromByteCount: group.fileSize, countStyle: .file))")
                                        .font(.subheadline)
                                        .fontWeight(.semibold)
                                    ForEach(group.filePaths, id: \.self) { path in
                                        Text(path)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(10)
                                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

struct PreviewSheetView: View {
    let item: MediaItem
    let isTranscribing: Bool
    let onCopyImage: () -> Void
    let onCopyOCR: () -> Void
    let onCopyTranscript: () -> Void
    let onTranscribeVideo: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(item.filename).font(.headline)
                Spacer()
                if item.isVideo && item.filePath != nil {
                    Button(isTranscribing ? "Transcribing..." : "Transcribe Audio") {
                        onTranscribeVideo()
                    }
                    .disabled(isTranscribing)
                }
                Button("Copy Image") { onCopyImage() }
                if !item.ocrText.isEmpty {
                    Button("Copy OCR") { onCopyOCR() }
                }
                if !item.transcriptText.isEmpty {
                    Button("Copy Transcript") { onCopyTranscript() }
                }
                Button("Close") { dismiss() }
            }

            if item.isVideo {
                VideoPreviewPlayerView(item: item)
                    .frame(maxWidth: .infinity, minHeight: 300, maxHeight: 360)
            } else {
                ThumbnailImageView(item: item, maxPixelSize: 1024, contentMode: .fit)
                    .frame(maxWidth: .infinity, minHeight: 300, maxHeight: 360)
            }

            HStack(spacing: 12) {
                Label(item.sourceType.rawValue, systemImage: item.sourceType == .photokit ? "photo.on.rectangle" : "folder")
                if let lat = item.latitude, let lon = item.longitude {
                    Label(String(format: "%.4f, %.4f", lat, lon), systemImage: "mappin.and.ellipse")
                }
                if item.hasFaces { Label("Faces detected", systemImage: "face.smiling") }
                if item.isICloudOnly { Label("iCloud-only", systemImage: "icloud") }
                if item.isHidden { Label("Hidden", systemImage: "lock.fill") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if !item.visualTags.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Detected Visual Scenes & Objects (Apple Vision)").font(.subheadline).fontWeight(.semibold)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(item.visualTags.components(separatedBy: ", "), id: \.self) { tag in
                                Text(tag)
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                            }
                        }
                    }
                }
            }

            if !item.ocrText.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Extracted OCR Text").font(.subheadline).fontWeight(.semibold)
                    ScrollView {
                        Text(item.ocrText)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 90)
                    .padding(8)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            if !item.transcriptText.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("On-Device Video Transcript").font(.subheadline).fontWeight(.semibold)
                    ScrollView {
                        Text(item.transcriptText)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 90)
                    .padding(8)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .padding()
        .frame(width: 700, alignment: .topLeading)
        .frame(minHeight: 440, maxHeight: 680, alignment: .topLeading)
    }
}

struct QuickSearchView: View {
    @ObservedObject var viewModel: LensVaultViewModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            TextField("Search scenes (tree, food, sunset), OCR text, or transcripts...", text: $viewModel.searchQuery)
                .textFieldStyle(.roundedBorder)
                .onChange(of: viewModel.searchQuery) { _, _ in
                    viewModel.reloadItems()
                }

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { index, item in
                        let isHighlighted = (index == viewModel.quickSearchSelectedIndex)
                        HStack(spacing: 10) {
                            ThumbnailImageView(item: item, maxPixelSize: 96, contentMode: .fill)
                                .frame(width: 40, height: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.filename).font(.headline).lineLimit(1)
                                if !item.visualTags.isEmpty {
                                    Text(item.visualTags)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else if !item.ocrText.isEmpty {
                                    Text(item.ocrText.replacingOccurrences(of: "\n", with: " "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else if !item.transcriptText.isEmpty {
                                    Text(item.transcriptText.replacingOccurrences(of: "\n", with: " "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Text(item.sourceType.rawValue).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isHighlighted ? Color.accentColor.opacity(0.22) : Color.clear)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            viewModel.quickSearchSelectedIndex = index
                            _ = viewModel.copyImageToPasteboard(item)
                            onClose()
                        }
                    }
                }
            }

            HStack {
                Text("↑↓ Navigate  •  ↵ Copy Image  •  ⌘↵ Copy OCR Text  •  Esc Close")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding()
        .frame(minWidth: 580, minHeight: 380)
    }
}

struct ContentView: View {
    @ObservedObject var viewModel: LensVaultViewModel
    private let gridColumns = [GridItem(.adaptive(minimum: 160, maximum: 200), spacing: 12)]

    var body: some View {
        NavigationSplitView {
            List(SidebarFilter.allCases, selection: $viewModel.selectedFilter) { filter in
                HStack {
                    if filter == .hidden {
                        Image(systemName: viewModel.isHiddenUnlocked ? "lock.open.fill" : "lock.fill")
                            .foregroundStyle(.secondary)
                    } else if filter == .places {
                        Image(systemName: "map")
                            .foregroundStyle(.secondary)
                    }
                    Text(filter.rawValue)
                }
                .tag(filter)
            }
            .navigationTitle("LensVault")
        } detail: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField("Search scenes (tree, sunset), OCR, filenames...", text: $viewModel.searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.searchQuery) { _, _ in
                            viewModel.reloadItems()
                        }

                    Picker("", selection: $viewModel.viewMode) {
                        ForEach(ViewMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 104)

                    Button("+ Folder") {
                        viewModel.addWatchedFolder()
                    }
                    .fixedSize()

                    Button("Sync Photos") {
                        viewModel.syncApplePhotos()
                    }
                    .disabled(viewModel.isIndexing)
                    .fixedSize()

                    Button("Convert") {
                        viewModel.showBatchConvertSheet = true
                    }
                    .disabled(viewModel.selectedItemIDs.isEmpty)
                    .fixedSize()

                    Button("PDF") {
                        viewModel.exportSelectedToPDF()
                    }
                    .disabled(viewModel.selectedItemIDs.isEmpty)
                    .fixedSize()
                }

                Text(viewModel.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if viewModel.selectedFilter == .hidden && !viewModel.isHiddenUnlocked {
                    VStack(spacing: 14) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.secondary)
                        Text("Hidden Album is Locked")
                            .font(.title3)
                            .fontWeight(.semibold)
                        Text("Hidden items are excluded from timeline, Quick Search, and MCP queries.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Unlock with Touch ID / Password") {
                            viewModel.unlockHiddenAlbum()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if viewModel.selectedFilter == .places {
                    PlacesMapWorkspaceView(viewModel: viewModel)
                } else if viewModel.selectedFilter == .duplicates {
                    DuplicatesWorkspaceView(viewModel: viewModel)
                } else if viewModel.items.isEmpty {
                    ContentUnavailableView(
                        viewModel.selectedFilter == .hidden ? "No Hidden Items" : (viewModel.searchQuery.isEmpty ? "No Indexed Media Yet" : "No Matches for \"\(viewModel.searchQuery)\""),
                        systemImage: viewModel.selectedFilter == .hidden ? "eye.slash" : "photo.on.rectangle.angled",
                        description: Text(
                            viewModel.selectedFilter == .hidden
                                ? "Right-click any photo or screenshot and choose Hide Item to store it here."
                                : (viewModel.searchQuery.isEmpty
                                    ? "Add a local folder or click Sync Photos to begin zero-import indexing."
                                    : "Click Sync Photos once to index built-in macOS Vision scene tags (tree, food, sky, car) and OCR text.")
                        )
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if viewModel.viewMode == .grid {
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 12) {
                            ForEach(viewModel.items) { item in
                                MediaGridCard(
                                    item: item,
                                    isSelected: viewModel.selectedItemIDs.contains(item.id),
                                    onTap: {
                                        let isCmd = NSEvent.modifierFlags.contains(.command)
                                        viewModel.toggleSelection(for: item, multiSelect: isCmd)
                                    },
                                    onDoubleTap: {
                                        viewModel.previewItem = item
                                    }
                                )
                                .contextMenu { itemContextMenu(for: item) }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } else {
                    List(viewModel.items, selection: $viewModel.selectedItemIDs) { item in
                        HStack(spacing: 10) {
                            ThumbnailImageView(item: item, maxPixelSize: 96, contentMode: .fill)
                                .frame(width: 44, height: 44)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.filename).font(.headline)
                                    if item.hasLocation {
                                        Image(systemName: "mappin.and.ellipse")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if item.hasFaces {
                                        Text("Faces").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(.quaternary, in: Capsule())
                                    }
                                    if item.isICloudOnly {
                                        Text("iCloud-only").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(.quaternary, in: Capsule())
                                    }
                                    Spacer()
                                    Text(item.sourceType.rawValue).font(.caption).foregroundStyle(.secondary)
                                }
                                if !item.visualTags.isEmpty {
                                    Text(item.visualTags)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else if !item.ocrText.isEmpty {
                                    Text(item.ocrText.replacingOccurrences(of: "\n", with: " "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else if !item.transcriptText.isEmpty {
                                    Text(item.transcriptText.replacingOccurrences(of: "\n", with: " "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .onTapGesture(count: 2) {
                            viewModel.previewItem = item
                        }
                        .contextMenu { itemContextMenu(for: item) }
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 960, minHeight: 620)
        .sheet(item: $viewModel.previewItem) { item in
            PreviewSheetView(
                item: item,
                isTranscribing: viewModel.isTranscribing,
                onCopyImage: { _ = viewModel.copyImageToPasteboard(item) },
                onCopyOCR: { _ = viewModel.copyOCRTextToPasteboard(item) },
                onCopyTranscript: { _ = viewModel.copyTranscriptToPasteboard(item) },
                onTranscribeVideo: { viewModel.transcribeVideo(item) }
            )
        }
        .sheet(isPresented: $viewModel.showBatchConvertSheet) {
            BatchConvertSheetView(viewModel: viewModel)
        }
    }

    @ViewBuilder
    private func itemContextMenu(for item: MediaItem) -> some View {
        Button("Preview & Details") { viewModel.previewItem = item }
        Button("Copy Image") { _ = viewModel.copyImageToPasteboard(item) }
        if !item.ocrText.isEmpty {
            Button("Copy OCR Text") { _ = viewModel.copyOCRTextToPasteboard(item) }
        }
        if !item.transcriptText.isEmpty {
            Button("Copy Transcript") { _ = viewModel.copyTranscriptToPasteboard(item) }
        }
        if item.isVideo && item.filePath != nil {
            Button("Transcribe Audio (On-Device)") { viewModel.transcribeVideo(item) }
        }
        Divider()
        if item.isHidden {
            Button("Unhide Item") { viewModel.setItemHidden(item, hidden: false) }
        } else {
            Button("Hide Item (Touch ID Album)") { viewModel.setItemHidden(item, hidden: true) }
        }
        if !item.isVideo {
            Divider()
            Menu("Convert To...") {
                ForEach(SupportedExportFormat.allCases.filter(\.isAvailableOnSystem)) { format in
                    Button(format.displayName) {
                        viewModel.convertItem(item, to: format)
                    }
                }
            }
        }
        if item.filePath != nil {
            Button("Reveal in Finder") { viewModel.revealInFinder(item) }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var viewModel: LensVaultViewModel

    var body: some View {
        Form {
            Section("Local HTTP MCP Server (127.0.0.1 only)") {
                Toggle("Enable Local HTTP MCP Server", isOn: $viewModel.httpMCPEnabled)
                HStack {
                    Text("Endpoint: \(viewModel.localHTTPEndpoint)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Copy HTTP Config") {
                        viewModel.copyToPasteboard(viewModel.httpConfigSnippet)
                    }
                }
            }
            Section("Standalone stdio MCP Config") {
                TextEditor(text: .constant(viewModel.stdioConfigSnippet))
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 100)
                Button("Copy stdio Config") {
                    viewModel.copyToPasteboard(viewModel.stdioConfigSnippet)
                }
            }
        }
        .padding()
        .frame(width: 500, height: 340)
    }
}

final class LensVaultAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first?.makeKeyAndOrderFront(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.windows.first?.makeKeyAndOrderFront(nil)
        }
        return true
    }
}

@main
struct LensVaultApp: App {
    @NSApplicationDelegateAdaptor(LensVaultAppDelegate.self) private var appDelegate
    @StateObject private var viewModel = LensVaultViewModel()
    private let quickSearch = QuickSearchPanelController()
    private let hotKeyManager = GlobalHotKeyManager()

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
                .onAppear {
                    let panelController = quickSearch
                    let vm = viewModel
                    hotKeyManager.register {
                        panelController.toggle(viewModel: vm)
                    }
                }
        }
        Settings {
            SettingsView(viewModel: viewModel)
        }
    }
}
