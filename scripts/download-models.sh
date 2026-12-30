#!/usr/bin/env bash
set -euo pipefail

MODELS_DIR="$HOME/Library/Application Support/LensVault/models"
mkdir -p "$MODELS_DIR"

cat << EOF
LensVault Model Directory: $MODELS_DIR

Expected Model Contract:
  - Semantic encoder (optional): siglip2-base.mlpackage (768-dim L2-normalized float32 output)
  - Whisper CLI (optional):      whisper-cli + ggml-base.en.bin

Place converted CoreML / Whisper weights into:
  $MODELS_DIR

When weights are absent, LensVault automatically falls back to SQLite FTS5 search.
EOF
