#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BIN="$ROOT_DIR/dist/LensVault.app/Contents/MacOS/LensVaultMCP"

if [[ -x "$APP_BIN" ]]; then
    exec "$APP_BIN" "$@"
fi

exec swift run --package-path "$ROOT_DIR" LensVaultMCP "$@"
