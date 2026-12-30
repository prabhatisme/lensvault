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

**LensVault** is an open-source, native macOS photo and video search application built in Swift and SwiftUI. It indexes both your **Apple Photos library** and arbitrary **local folders** (Desktop, Downloads, Screenshots, external drives) **in place**—with zero file copying, sub-50ms hybrid search, on-device Apple Vision OCR, Touch ID Hidden Album, cross-source visual near-duplicate detection, Places MapKit view, on-device video audio transcription, and a built-in **Model Context Protocol (MCP)** server so AI agents (Claude Desktop, Gemini, Antigravity) can privately search your media library.

## Why LensVault?

Most local media search tools either lock you into proprietary closed-source binaries, run heavy Electron shells, or force you to duplicate gigabytes of photos into a separate vault. LensVault uses native Apple frameworks (`PhotoKit`, `FSEvents`, `Vision`, `Accelerate`, `ImageIO`, `CoreText`, `PDFKit`, `LocalAuthentication`, `MapKit`, `Speech`, `AVFoundation`, `Network`, and `SQLite3`) with **zero external package dependencies**.

| Feature / Capability | Photsy (Commercial) | SCM (Open Source) | **LensVault (Open Source)** |
| :--- | :--- | :--- | :--- |
| **Zero-Import (Read in Place)** | Yes (PhotoKit + folders) | No (copies into vault) | **Yes** (`PhotoKit` + `FSEvents`) |
| **Sub-50ms Hybrid Search** | Yes (Local AI + OCR) | Yes (CLIP/SigLIP2 + OCR) | **Yes** (SQLite FTS5 + Accelerate/RRF) |
| **Quick Search Return-to-Copy** | Yes | No | **Yes** (`↑↓`, `↵` copy image, `⌘↵` copy OCR) |
| **True Searchable PDF Export** | Yes | No | **Yes** (CoreText invisible Vision OCR layer) |
| **Touch ID Locked Hidden Album** | Yes | No | **Yes** (`LAContext`, auto-locks, hidden from MCP) |
| **Cross-Source Visual Near-Duplicates** | No (exact folder-only) | Partial | **Yes** (Apple Vision feature prints across Photos + folders) |
| **Batch Format Converter** | Yes | No | **Yes** (AVIF, HEIC, TIFF, PNG, JPEG, optional WebP) |
| **Places Map View (GPS)** | Yes | No | **Yes** (Native `MapKit` + EXIF & PhotoKit GPS) |
| **On-Device Video Audio Transcription** | No | Yes (Whisper) | **Yes** (`Speech` on-device + `AVAssetReader`) |
| **Built-in MCP Server** | No | No | **Yes** (Local `127.0.0.1` HTTP toggle + standalone `stdio`) |
| **Native Shell / Runtime** | Native macOS | Python / Web UI | **Native SwiftUI** (no Electron) |

## Core Features

<p align="center">
  <img src="docs/assets/lensvault-features.png" alt="LensVault Core Features Overview" width="100%" />
</p>

- **Zero-Import Indexing (`PhotoKit` + `FSEvents`):** Syncs Apple Photos albums, favorites, GPS coordinates, and screenshots alongside watched local folders without duplicating or modifying original files. Enforces `isNetworkAccessAllowed = false` by default so **Optimize Mac Storage** libraries never trigger surprise iCloud downloads.
- **Hybrid Search Engine (`SQLite WAL` + `FTS5` + `Accelerate`):** Combines full-text search (filenames, OCR text, video transcripts) with quantized `Float16` vector embeddings evaluated in Float32 chunks via Apple Accelerate (`vDSP_mmul`). Merges results using **Reciprocal Rank Fusion (RRF)** and falls back cleanly to FTS5-only when optional CoreML weights are not installed.
- **Keyboard-First Quick Search (`Cmd+Shift+Space`):** Spotlight-style floating `NSPanel` built with Carbon `RegisterEventHotKey` (no Accessibility permissions required). Navigate with `↑`/`↓`, press `Return` to copy the matched image and close, `Cmd+Return` to copy extracted OCR text, or `Esc` to dismiss.
- **True Searchable PDF Export:** Combines selected images into a multi-page PDF via `CoreGraphics` + `CoreText` (`CTLineDraw` in `.invisible` mode), embedding selectable, Spotlight-searchable Vision OCR text behind every page.
- **Touch ID Locked Hidden Album:** Protects private items behind macOS Touch ID / password (`LAContext`), auto-locks when navigating away, preserves hidden status across re-indexes, and strictly excludes hidden items from the timeline, Quick Search, duplicates, and MCP queries.
- **Cross-Source Visual Near-Duplicate Finder:** Pairs exact SHA-256 duplicate detection with Apple Vision perceptual feature prints (`VNGenerateImageFeaturePrintRequest`, plus pure-CPU fallback) to cluster resized or re-compressed copies across **both Apple Photos and watched folders**, with a live similarity threshold slider (`0.15`–`0.55`).
- **Batch Format Converter:** Converts selected photos and screenshots (from both watched folders and local Apple Photos) in one batch to **AVIF, HEIC, TIFF, PNG, or JPEG** natively via `ImageIO`, plus optional **WebP** when `cwebp` (`brew install webp`) is installed.
- **Places Map View:** Plots geotagged Apple Photos (`PHAsset.location`) and local EXIF GPS images on a native macOS `MapKit` map with thumbnail pins and click-to-preview.
- **On-Device Video Audio Transcription:** Extracts 16kHz mono PCM audio natively via `AVAssetReader` (zero `ffmpeg` dependency) and transcribes spoken dialogue strictly on-device via Apple's `Speech` framework (`requiresOnDeviceRecognition = true`), indexing transcripts directly into SQLite FTS5.
- **Built-in Dual-Transport MCP Server:** Expose your local media library to AI assistants via either an in-app **127.0.0.1 HTTP** server toggle or the standalone **stdio** binary (`LensVaultMCP`), sharing the SQLite database safely in **WAL mode**.

## Live Preview on macOS

<p align="center">
  <img src="docs/assets/lensvault-app-live.png" alt="LensVault running natively on macOS with Apple Photos synced" width="100%" />
</p>

*LensVault running natively on macOS: unified sidebar filters (All, Screenshots, Downloads, Videos, Favorites, Places, Duplicates, Watched Folders, Hidden), instant search bar, Apple Photos sync with automatic `iCloud-only` tagging, thumbnail grid & list switcher, and double-click preview sheet with selectable OCR and transcript text.*

## Architecture

```mermaid
flowchart LR
    subgraph Sources["Zero-Import Sources"]
        PK["Apple Photos (PhotoKit, local-only + GPS)"]
        FS["Watched Folders (FSEvents + EXIF GPS)"]
    end

    subgraph Engine["LensVaultCore (Swift)"]
        IDX["MediaIndexer + VisionAnalyzer (OCR / Faces / FeaturePrint)"]
        SPEECH["VideoAudioExtractor + SpeechTranscriber (On-Device)"]
        DUP["DuplicateFinder (SHA-256 + Cross-Source Visual Clustering)"]
        VEC["VectorIndex (Float16 -> Float32 vDSP_mmul)"]
        RRF["HybridRanker (Reciprocal Rank Fusion)"]
    end

    subgraph Storage["Local Storage (WAL Mode)"]
        DB["SQLite3 (media_items + FTS5 + feature_print + GPS)"]
    end

    subgraph Interfaces["Native App & AI Agents"]
        GUI["LensVaultApp (SwiftUI Grid, MapKit Places, Touch ID Hidden, Quick Search)"]
        HTTP["Local HTTP MCP (127.0.0.1:48120)"]
        STDIO["LensVaultMCP (Standalone stdio Binary)"]
    end

    PK --> IDX
    FS --> IDX
    FS --> SPEECH
    IDX --> DB
    SPEECH --> DB
    DB --> DUP
    DB --> RRF
    VEC --> RRF
    RRF --> GUI
    DB --> HTTP
    DB --> STDIO
```

## Project Structure

```text
lensvault/
├── Package.swift                          # SwiftPM manifest (macOS 15+, zero external deps)
├── LICENSE                                # MIT License
├── README.md
├── .github/workflows/release.yml          # Auto-builds & publishes macOS DMG/ZIP releases on v* tags
├── docs/assets/                           # Hero banner, feature graphic, live macOS screenshot
├── Sources/
│   ├── LensVaultApp/
│   │   └── LensVaultApp.swift             # SwiftUI Grid/List, Places Map, Duplicates, Batch Convert, Touch ID Hidden, Quick Search
│   ├── LensVaultCore/
│   │   ├── Models.swift                   # MediaItem, SearchResult, DuplicateGroup, NearDuplicateGroup, BatchConversionSummary
│   │   ├── DatabaseStore.swift            # SQLite3 WAL + FTS5 dual-identity store (hidden, feature_print, GPS, transcripts)
│   │   ├── VectorIndex.swift              # Float16 storage, Accelerate vDSP_mmul cosine search, RRF
│   │   ├── EmbeddingProvider.swift        # Pluggable CoreML/ONNX interface + FTS5-only fallback
│   │   ├── VisionAnalyzer.swift           # Apple Vision OCR, bounding boxes, faces, and perceptual feature prints
│   │   ├── LocationMetadataExtractor.swift # EXIF GPS and ISO 6709 coordinate extractor
│   │   ├── MediaIndexer.swift             # Incremental folder & local-only PhotoKit indexer
│   │   ├── PhotoKitWatcher.swift          # Testable PhotoLibraryProvider + iCloud-safe loader + PHAsset GPS
│   │   ├── FSEventsWatcher.swift          # Real-time macOS FSEvents folder watcher
│   │   ├── DuplicateFinder.swift          # Exact SHA-256 + cross-source visual near-duplicate clustering
│   │   ├── ImageConverter.swift           # Native ImageIO AVIF/HEIC/TIFF/PNG/JPEG + optional cwebp batch converter
│   │   ├── PDFExporter.swift              # CoreGraphics + CoreText invisible OCR searchable PDF exporter
│   │   ├── VideoAudioExtractor.swift      # Native AVAssetReader 16kHz WAV + on-device SpeechTranscriber
│   │   ├── MCPProtocol.swift              # JSON-RPC 2.0 MCP tool router (6 tools)
│   │   └── LocalHTTPMCPServer.swift       # Native Network.framework 127.0.0.1 HTTP MCP server
│   └── LensVaultMCP/
│       └── main.swift                     # Standalone stdio MCP server executable
├── Tests/
│   └── LensVaultCoreTests/
│       └── LensVaultCoreTests.swift       # 13 Swift Testing unit tests
└── scripts/
    ├── build.sh                           # Release build + LensVault.app bundle + Info.plist + ad-hoc sign
    ├── release.sh                         # Packages macOS .dmg, .zip, and SHA256SUMS.txt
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

# 2. Run the unit test suite (13 Swift Testing tests)
swift test

# 3. Build release binaries, package dist/LensVault.app with Info.plist, and ad-hoc sign
./scripts/build.sh

# 4. Launch the native macOS app
open dist/LensVault.app
```

> **Why `./scripts/build.sh`?** Running a bare SwiftPM binary triggers a macOS TCC crash when requesting Apple Photos or Speech permissions. `build.sh` wraps the compiled binaries into `dist/LensVault.app` with `NSPhotoLibraryUsageDescription` and `NSSpeechRecognitionUsageDescription` in `Info.plist` and applies ad-hoc signing (`codesign --force --deep --sign -`).

## Packaging & GitHub Releases

### Option A: Automatic GitHub Release via Tag Push (GitHub Actions)
Pushing any `v*` tag triggers `.github/workflows/release.yml` on `macos-15`, which runs `swift test`, builds the `.dmg` and `.zip`, generates `SHA256SUMS.txt`, and publishes them automatically to the repository's **Releases** tab:

```bash
git tag v0.2.0
git push origin v0.2.0
```

### Option B: Local Build + Manual Release via `gh` CLI

```bash
./scripts/release.sh v0.2.0
gh release create v0.2.0 \
  dist/LensVault-v0.2.0-macOS-arm64.dmg \
  dist/LensVault-v0.2.0-macOS-arm64.zip \
  dist/SHA256SUMS.txt \
  --title "LensVault v0.2.0" \
  --generate-notes
```

## MCP Server Setup (AI Agents)

LensVault exposes **6 local-only MCP tools** over JSON-RPC 2.0 (hidden album items are always excluded):

| Tool Name | Arguments | Description |
| :--- | :--- | :--- |
| `search_media` | `query` (string), `limit` (int) | Hybrid FTS5 + optional vector search across filenames, OCR text, and transcripts |
| `get_media_details` | `id` (string) | Full metadata, GPS coordinates, file path / PhotoKit ID, OCR text, and transcript |
| `find_duplicates` | *(none)* | Exact SHA-256 duplicate groups across local indexed files (skips iCloud-only items) |
| `find_near_duplicates` | `maxDistance` (number) | Cross-source visual near-duplicate groups across Apple Photos and watched folders |
| `list_recent_screenshots` | `limit` (int) | Most recent indexed screenshots ordered chronologically |
| `list_geotagged_media` | `limit` (int) | Geotagged photos and videos with GPS coordinates |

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

## Roadmap

- [x] **MVP + P0–P2 Shipped:** Zero-import `PhotoKit` (`isNetworkAccessAllowed = false`) + `FSEvents` indexer, SQLite WAL + FTS5, Accelerate `vDSP_mmul` + RRF hybrid ranker, Apple Vision OCR & faces, keyboard-first Quick Search (`Cmd+Shift+Space`), true searchable PDF export, Touch ID locked Hidden Album, cross-source visual near-duplicate finder, batch AVIF/HEIC/TIFF/PNG/JPEG/WebP converter, native `MapKit` Places view, on-device `Speech` video transcription, 6-tool dual-transport MCP server, and automated GitHub Releases (`DMG` + `ZIP`).
- [ ] **V1.0:** Bundled CoreML SigLIP2 / OpenCLIP semantic embedding runner with idle unload timer, and screenshot auto-rename preview (dry-run + undo).
- [ ] **V1.1:** Identity-based Face Grouping (local CoreML face-embedding model + clustering) and Apple Developer ID notarization for Gatekeeper-free installs.

## License

MIT License — see [LICENSE](LICENSE) for details.
