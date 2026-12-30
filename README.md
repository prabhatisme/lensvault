# LensVault

Open-source, local-first AI photo and video search for macOS 15+ (Swift / SwiftUI).

## Highlights

- **Zero-Import Indexing:** Indexes Apple Photos (`PhotoKit`, `isNetworkAccessAllowed = false`) and local folders (`FSEvents`) in place without copying files.
- **Sub-50ms Hybrid Search:** SQLite WAL + FTS5 full-text search merged with Accelerate/BLAS cosine similarity via Reciprocal Rank Fusion (RRF), with FTS5-only fallback when weights are absent.
- **Built-in MCP Server:** Standalone `stdio` binary (`LensVaultMCP`) for Claude Desktop, Gemini, and Antigravity, plus an in-app `127.0.0.1` HTTP server toggle.
- **Native macOS Utilities:** Global `Cmd+Shift+Space` Quick Search (`RegisterEventHotKey` + non-activating `NSPanel`), SHA-256 duplicate finder, and native ImageIO HEIC/PNG/JPEG conversion.

## Build & Test

```bash
swift test
./scripts/build.sh
```

`scripts/build.sh` compiles the release binaries, packages `dist/LensVault.app` with `Info.plist` (`NSPhotoLibraryUsageDescription`), and applies ad-hoc signing so macOS TCC allows `PhotoKit` access.

## Standalone MCP Setup (stdio)

```json
{
  "mcpServers": {
    "lensvault": {
      "command": "/path/to/lensvault/scripts/run-mcp.sh",
      "args": []
    }
  }
}
```

## Optional Model Weights

```bash
./scripts/download-models.sh
```

Weights live in `~/Library/Application Support/LensVault/models/`.
