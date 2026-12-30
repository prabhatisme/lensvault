<p align="center">
  <img src="docs/assets/lensvault-hero.png" alt="LensVault — Open-Source Local-First AI Photo & Video Search for macOS" width="100%" />
</p>

<p align="center">
  <strong>macOS 15+ (Sequoia)</strong> •
  <strong>Swift 5.10 / 6.0 &amp; SwiftUI</strong> •
  <strong>Zero External Dependencies</strong> •
  <strong>Built-in MCP (stdio + 127.0.0.1 HTTP)</strong> •
  <strong>MIT License</strong>
</p>

# LensVault

**LensVault** is an open-source, native macOS photo and video search application built in Swift and SwiftUI. It indexes both your **Apple Photos library** and arbitrary **local folders** (Desktop, Downloads, Screenshots, external drives) **in place**—with zero file copying, sub-50ms hybrid search, on-device Apple Vision OCR, and a built-in **Model Context Protocol (MCP)** server so AI agents (Claude Desktop, Gemini, Antigravity) can privately search your media library.

## Why LensVault?

Most local media search tools either lock you into proprietary closed-source binaries, run heavy Electron shells, or force you to duplicate gigabytes of photos into a separate vault. LensVault uses native Apple frameworks (`PhotoKit`, `FSEvents`, `Vision`, `Accelerate`, `ImageIO`, `AVFoundation`, `Network`, and `SQLite3`) with **zero external package dependencies**.

| Feature / Capability | Photsy (Commercial) | SCM (Open Source) | **LensVault (Open Source)** |
| :--- | :--- | :--- | :--- |
| **Zero-Import (Read in Place)** | Yes (PhotoKit + folders) | No (copies into vault) | **Yes** (`PhotoKit` + `FSEvents`) |
| **Sub-50ms Hybrid Search** | Yes (Local AI + OCR) | Yes (CLIP/SigLIP2 + OCR) | **Yes** (SQLite FTS5 + Accelerate/RRF) |
| **Apple Photos iCloud-Safe Policy** | Partial | N/A | **Yes** (`isNetworkAccessAllowed = false`) |
| **Video Dialogue Search** | No | Yes (Whisper) | **Yes** (`AVAssetReader` + optional `whisper-cli`) |
| **Built-in MCP Server** | No | No | **Yes** (Local `127.0.0.1` HTTP toggle + standalone `stdio`) |
| **Native Shell / Runtime** | Native macOS | Python / Web UI | **Native SwiftUI** (no Electron) |

## Core Features

<p align="center">
  <img src="docs/assets/lensvault-features.png" alt="LensVault Core Features Overview" width="100%" />
</p>

- **Zero-Import Indexing (`PhotoKit` + `FSEvents`):** Syncs Apple Photos albums, favorites, and screenshots alongside watched local folders without duplicating or modifying original files. Enforces `isNetworkAccessAllowed = false` by default so **Optimize Mac Storage** libraries never trigger surprise iCloud downloads.
- **Hybrid Search Engine (`SQLite WAL` + `FTS5` + `Accelerate`):** Combines full-text search (filenames, OCR text, video transcripts) with quantized `Float16` vector embeddings evaluated in Float32 chunks via Apple Accelerate (`vDSP_mmul`). Merges results using **Reciprocal Rank Fusion (RRF)** and falls back cleanly to FTS5-only when optional CoreML weights are not installed.
- **On-Device Apple Vision OCR & Face Detection:** Runs hardware-accelerated `VNRecognizeTextRequest` and `VNDetectFaceRectanglesRequest` on both watched local folders and cached local Apple Photos thumbnails—zero model downloads required.
- **Global Quick Search Overlay (`Cmd+Shift+Space`):** Spotlight-style floating search panel built with Carbon `RegisterEventHotKey` (requires **no** macOS Accessibility permissions) and a non-activating `NSPanel` that appears cleanly over full-screen apps.
- **iCloud-Safe Exact Duplicate Finder:** Detects exact cross-folder duplicates using a fast file-size pre-filter followed by streaming `CryptoKit` SHA-256 hashing, automatically skipping `iCloud-only` PhotoKit assets.
- **Quick Actions (Native macOS Utilities):** Convert local images between **HEIC, PNG, and JPEG** via `ImageIO`, combine multiple selected images into a multi-page **PDF** via `CoreGraphics`, and reveal items in Finder.
- **Native Video Audio Extraction:** Extracts 16kHz mono 16-bit PCM `.wav` tracks via `AVAssetReader` (zero `ffmpeg` dependency) for optional on-demand `whisper-cli` dialogue transcription.
- **Built-in Dual-Transport MCP Server:** Expose your local media library to AI assistants via either an in-app **127.0.0.1 HTTP** server toggle or the standalone **stdio** binary (`LensVaultMCP`), sharing the SQLite database safely in **WAL mode**.

## Live Preview on macOS

<p align="center">
  <img src="docs/assets/lensvault-app-live.png" alt="LensVault running natively on macOS with Apple Photos synced" width="100%" />
</p>

*LensVault running natively on macOS: unified sidebar filters, instant search bar, Apple Photos sync with automatic `iCloud-only` tagging, thumbnail grid & list switcher, and double-click preview sheet with selectable OCR text.*

## Architecture

```mermaid
flowchart LR
    subgraph Sources["Zero-Import Sources"]
        PK["Apple Photos (PhotoKit, local-only)"]
        FS["Watched Folders (FSEvents)"]
    end

    subgraph Engine["LensVaultCore (Swift)"]
        IDX["MediaIndexer + VisionAnalyzer (OCR / Faces)"]
        DUP["DuplicateFinder (Size Pre-Filter + SHA-256)"]
        VEC["VectorIndex (Float16 -> Float32 vDSP_mmul)"]
        RRF["HybridRanker (Reciprocal Rank Fusion)"]
    end

    subgraph Storage["Local Storage (WAL Mode)"]
        DB["SQLite3 (media_items + FTS5)"]
    end

    subgraph Interfaces["Native App & AI Agents"]
        GUI["LensVaultApp (SwiftUI Grid + Cmd+Shift+Space Panel)"]
        HTTP["Local HTTP MCP (127.0.0.1:48120)"]
        STDIO["LensVaultMCP (Standalone stdio Binary)"]
    end

    PK --> IDX
    FS --> IDX
    IDX --> DB
    IDX --> DUP
    DB --> RRF
    VEC --> RRF
    RRF --> GUI
    DB --> HTTP
    DB --> STDIO
```

### Data Model & Concurrency
- **Dual Asset Identity:** The `media_items` SQLite table tracks `source_type` (`photokit` vs. `filesystem`), storing `ph_asset_local_identifier` for Apple Photos assets and `file_path` for watched folders.
- **Multi-Process WAL Concurrency:** `PRAGMA journal_mode=WAL;` and `PRAGMA busy_timeout=5000;` allow `LensVaultApp` (writer) and standalone `LensVaultMCP` processes (readers) to run concurrently without `SQLITE_BUSY` lock errors.
- **Memory Discipline:** Idle RAM stays minimal with semantic encoders unloaded when idle; active search RAM scales only with the mmap working set and loaded optional CoreML weights.

## Project Structure

```text
lensvault/
├── Package.swift                          # SwiftPM manifest (macOS 15+, zero external deps)
├── LICENSE                                # MIT License
├── README.md
├── docs/
│   └── assets/                            # Hero banner, feature graphic, live macOS screenshot
├── Sources/
│   ├── LensVaultApp/
│   │   └── LensVaultApp.swift             # SwiftUI Grid/List UI, Preview sheet, Quick Search panel, Settings
│   ├── LensVaultCore/
│   │   ├── Models.swift                   # MediaItem, SearchResult, DuplicateGroup, ModelContract
│   │   ├── DatabaseStore.swift            # SQLite3 WAL + FTS5 dual-identity store
│   │   ├── VectorIndex.swift              # Float16 storage, Accelerate vDSP_mmul cosine search, RRF
│   │   ├── EmbeddingProvider.swift        # Pluggable CoreML/ONNX interface + FTS5-only fallback
│   │   ├── VisionAnalyzer.swift           # Apple Vision OCR & face detection (URL + CGImage)
│   │   ├── MediaIndexer.swift             # Incremental folder & local-only PhotoKit indexer
│   │   ├── PhotoKitWatcher.swift          # Testable PhotoLibraryProvider + iCloud-safe loader
│   │   ├── FSEventsWatcher.swift          # Real-time macOS FSEvents folder watcher
│   │   ├── DuplicateFinder.swift          # Size pre-filter + streaming SHA-256 duplicate detector
│   │   ├── ImageConverter.swift           # Native ImageIO HEIC / PNG / JPEG converter
│   │   ├── PDFExporter.swift              # Native CoreGraphics multi-image PDF exporter
│   │   ├── VideoAudioExtractor.swift      # Native AVAssetReader 16kHz mono WAV extractor
│   │   ├── MCPProtocol.swift              # JSON-RPC 2.0 MCP tool router
│   │   └── LocalHTTPMCPServer.swift       # Native Network.framework 127.0.0.1 HTTP MCP server
│   └── LensVaultMCP/
│       └── main.swift                     # Standalone stdio MCP server executable
├── Tests/
│   └── LensVaultCoreTests/
│       └── LensVaultCoreTests.swift       # 8 Swift Testing unit tests (WAL/FTS5, vDSP/RRF, MCP, etc.)
└── scripts/
    ├── build.sh                           # Release build + LensVault.app bundle + Info.plist + ad-hoc sign
    ├── download-models.sh                 # Optional SigLIP2 / Whisper weight setup helper
    └── run-mcp.sh                         # Standalone stdio MCP launcher
```

## Getting Started

### Requirements
- **macOS 15.0 (Sequoia) or later** (Apple Silicon recommended)
- **Swift 5.10+ / 6.0+** (works with standard macOS Command Line Tools—full Xcode is not required)

### Build, Test & Launch

```bash
# 1. Clone the repository
git clone https://github.com/prabhatisme/lensvault.git
cd lensvault

# 2. Run the unit test suite (8 Swift Testing tests)
swift test

# 3. Build release binaries, package dist/LensVault.app with Info.plist, and ad-hoc sign
./scripts/build.sh

# 4. Launch the native macOS app
open dist/LensVault.app
```

> **Why `./scripts/build.sh`?** Running a bare SwiftPM binary triggers a macOS TCC crash when requesting Apple Photos access. `build.sh` wraps the compiled binaries into `dist/LensVault.app` with `NSPhotoLibraryUsageDescription` in `Info.plist` and applies ad-hoc signing (`codesign --force --deep --sign -`).

## MCP Server Setup (AI Agents)

LensVault exposes **4 local-only MCP tools** over JSON-RPC 2.0:

| Tool Name | Arguments | Description |
| :--- | :--- | :--- |
| `search_media` | `query` (string), `limit` (int) | Hybrid FTS5 + optional vector search across filenames, OCR text, and transcripts |
| `get_media_details` | `id` (string) | Full metadata, file path / PhotoKit ID, OCR text, and transcript for an item |
| `find_duplicates` | *(none)* | Exact SHA-256 duplicate groups across local indexed files (skips iCloud-only items) |
| `list_recent_screenshots` | `limit` (int) | Most recent indexed screenshots ordered chronologically |

### Option 1: Standalone `stdio` (Claude Desktop, Gemini CLI, Antigravity)

```json
{
  "mcpServers": {
    "lensvault": {
      "command": "/absolute/path/to/lensvault/scripts/run-mcp.sh",
      "args": []
    }
  }
}
```

### Option 2: Local `127.0.0.1` HTTP Server (In-App Toggle)
Open **LensVault → Settings (`Cmd+,`)**, turn on **Enable Local HTTP MCP Server**, and connect your client to `127.0.0.1:48120/mcp` (health check at `GET /health`).

## Optional Local AI Model Weights

LensVault works out of the box using Apple Vision OCR and SQLite FTS5. To add semantic vector search or video dialogue transcription, run:

```bash
./scripts/download-models.sh
```

Weights live in `~/Library/Application Support/LensVault/models/`:
- **Semantic Embeddings:** `siglip2-base.mlpackage` (768-dim L2-normalized float32 output)
- **Video Transcription:** `whisper-cli` + `ggml-base.en.bin`

## Roadmap

- [x] **MVP:** Zero-import `PhotoKit` (`isNetworkAccessAllowed = false`) + `FSEvents` indexer, SQLite WAL + FTS5, Accelerate `vDSP_mmul` + RRF hybrid ranker, Apple Vision OCR & face-presence filter, Thumbnail Grid & Preview sheet, `Cmd+Shift+Space` Quick Search, SHA-256 duplicate finder, HEIC/PNG/JPEG + PDF Quick Actions, and dual-transport MCP server (`stdio` + `127.0.0.1` HTTP).
- [ ] **V1.0:** Bundled CoreML SigLIP2/CLIP inference loader with idle unload timer, on-demand `whisper-cli` video transcript timeline viewer, and screenshot auto-rename preview (dry-run + undo).
- [ ] **V1.1:** Identity-based Face Grouping (local CoreML face-embedding model + clustering) and WebP export via `libwebp`.

## License

MIT License — see [LICENSE](LICENSE) for details.
