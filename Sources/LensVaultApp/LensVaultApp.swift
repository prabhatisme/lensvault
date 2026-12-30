import AppKit
import Carbon
import LensVaultCore
import Photos
import SwiftUI
import UniformTypeIdentifiers

enum SidebarFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case screenshots = "Screenshots"
    case downloads = "Downloads"
    case videos = "Videos"
    case favorites = "Favorites"
    case duplicates = "Duplicates"
    case watchedFolders = "Watched Folders"

    var id: String { rawValue }
}

@MainActor
final class LensVaultViewModel: ObservableObject {
    @Published var selectedFilter: SidebarFilter = .all {
        didSet { reloadItems() }
    }
    @Published var searchQuery: String = ""
    @Published var items: [MediaItem] = []
    @Published var selectedItemIDs: Set<String> = []
    @Published var duplicateGroups: [DuplicateGroup] = []
    @Published var watchedFolders: [String] = []
    @Published var isIndexing: Bool = false
    @Published var httpMCPEnabled: Bool = false {
        didSet { syncHTTPMCPServer() }
    }
    @Published var httpMCPPort: Int = 48120
    @Published var statusMessage: String = "Ready (FTS5 fallback active until model weights are installed)"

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
        statusMessage = "Requesting Apple Photos access..."

        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard status == .authorized || status == .limited else {
                isIndexing = false
                statusMessage = "Apple Photos access not granted."
                return
            }

            let dbPath = store.path
            do {
                let count = try await Task.detached(priority: .userInitiated) {
                    let bgStore = try DatabaseStore(path: dbPath)
                    let indexer = MediaIndexer(store: bgStore, enableVision: false)
                    return try await indexer.syncPhotoLibrary(
                        provider: SystemPhotoLibraryProvider(),
                        allowNetworkAccess: false
                    )
                }.value
                isIndexing = false
                statusMessage = "Synced \(count) Apple Photos assets (local-only iCloud policy)."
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
        statusMessage = "Indexing \(folders.count) folder(s)..."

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

    func convertItem(_ item: MediaItem, to format: SupportedExportFormat) {
        guard let path = item.filePath else {
            statusMessage = "Conversion is only available for local filesystem items."
            return
        }
        let sourceURL = URL(fileURLWithPath: path)
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [format.utType]
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        savePanel.nameFieldStringValue = "\(baseName).\(format.fileExtension)"
        guard savePanel.runModal() == .OK, let destURL = savePanel.url else { return }

        do {
            try ImageConverter.convert(sourceURL: sourceURL, destinationURL: destURL, format: format)
            statusMessage = "Converted \(item.filename) to \(destURL.lastPathComponent)."
        } catch {
            statusMessage = "Conversion failed: \(error.localizedDescription)"
        }
    }

    func exportSelectedToPDF() {
        let selectedItems = items.filter { selectedItemIDs.contains($0.id) }
        let localURLs = selectedItems.compactMap { item -> URL? in
            guard !item.isVideo, let path = item.filePath else { return nil }
            return URL(fileURLWithPath: path)
        }
        guard !localURLs.isEmpty else {
            statusMessage = "Select one or more local images to export as PDF."
            return
        }

        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.pdf]
        savePanel.nameFieldStringValue = "LensVault-Export.pdf"
        guard savePanel.runModal() == .OK, let destURL = savePanel.url else { return }

        do {
            try PDFExporter.combineImages(localURLs, to: destURL)
            statusMessage = "Exported \(localURLs.count) image(s) to \(destURL.lastPathComponent)."
        } catch {
            statusMessage = "PDF export failed: \(error.localizedDescription)"
        }
    }

    func revealInFinder(_ item: MediaItem) {
        guard let path = item.filePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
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
            if selectedFilter == .duplicates {
                duplicateGroups = try store.findDuplicateGroups()
            } else {
                duplicateGroups = []
            }

            let baseItems: [MediaItem]
            if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                baseItems = try store.fetchAll(limit: 300)
            } else {
                let hits = try store.searchFTS(query: searchQuery, limit: 150)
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
            case .duplicates:
                let dupIDs = Set(duplicateGroups.flatMap(\.itemIDs))
                items = baseItems.filter { dupIDs.contains($0.id) }
            case .watchedFolders:
                items = baseItems.filter { $0.sourceType == .filesystem }
            }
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

/// Non-activating NSPanel overlay for global Quick Search (Cmd+Shift+Space).
@MainActor
final class QuickSearchPanelController {
    private var panel: NSPanel?

    func toggle(viewModel: LensVaultViewModel) {
        if let panel, panel.isVisible {
            panel.orderOut(nil)
            return
        }

        let panel = self.panel ?? makePanel(viewModel: viewModel)
        self.panel = panel
        panel.center()
        panel.orderFrontRegardless()
    }

    private func makePanel(viewModel: LensVaultViewModel) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.contentView = NSHostingView(rootView: QuickSearchView(viewModel: viewModel))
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

struct QuickSearchView: View {
    @ObservedObject var viewModel: LensVaultViewModel

    var body: some View {
        VStack(spacing: 12) {
            TextField("Search photos, OCR text, or video transcripts...", text: $viewModel.searchQuery)
                .textFieldStyle(.roundedBorder)
                .onChange(of: viewModel.searchQuery) { _, _ in
                    viewModel.reloadItems()
                }

            List(viewModel.items) { item in
                HStack {
                    Text(item.filename).font(.headline)
                    Spacer()
                    Text(item.sourceType.rawValue).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .frame(minWidth: 560, minHeight: 360)
    }
}

struct ContentView: View {
    @ObservedObject var viewModel: LensVaultViewModel

    var body: some View {
        NavigationSplitView {
            List(SidebarFilter.allCases, selection: $viewModel.selectedFilter) { filter in
                Text(filter.rawValue).tag(filter)
            }
            .navigationTitle("LensVault")
        } detail: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField("Hybrid search (OCR, filenames, transcripts)...", text: $viewModel.searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.searchQuery) { _, _ in
                            viewModel.reloadItems()
                        }

                    Button("Add Folder...") {
                        viewModel.addWatchedFolder()
                    }

                    Button("Sync Photos") {
                        viewModel.syncApplePhotos()
                    }
                    .disabled(viewModel.isIndexing)

                    Button("Export PDF") {
                        viewModel.exportSelectedToPDF()
                    }
                    .disabled(viewModel.selectedItemIDs.isEmpty)

                    Button("Re-index") {
                        viewModel.reindexWatchedFolders()
                    }
                    .disabled(viewModel.isIndexing || viewModel.watchedFolders.isEmpty)
                }

                Text(viewModel.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if viewModel.items.isEmpty {
                    ContentUnavailableView(
                        "No Indexed Media Yet",
                        systemImage: "photo.on.rectangle.angled",
                        description: Text("Add a local folder or click Sync Photos to begin zero-import indexing.")
                    )
                } else {
                    List(viewModel.items, selection: $viewModel.selectedItemIDs) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.filename).font(.headline)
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
                            if !item.ocrText.isEmpty {
                                Text(item.ocrText).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .contextMenu {
                            if item.filePath != nil {
                                Button("Reveal in Finder") { viewModel.revealInFinder(item) }
                                Divider()
                                if !item.isVideo {
                                    Button("Convert to PNG...") { viewModel.convertItem(item, to: .png) }
                                    Button("Convert to JPEG...") { viewModel.convertItem(item, to: .jpeg) }
                                    Button("Convert to HEIC...") { viewModel.convertItem(item, to: .heic) }
                                }
                            }
                        }
                    }
                }
            }
            .padding()
        }
        .frame(minWidth: 920, minHeight: 580)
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

@main
struct LensVaultApp: App {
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
