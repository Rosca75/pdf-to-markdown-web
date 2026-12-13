#!/usr/bin/env bash
# App Service startup command: bash /home/site/wwwroot/startup.sh
# /home is a network share (no exec bit, possibly read-only with run-from-package),
# so the binary is copied to local /tmp and executed from there.
set -euo pipefail
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$(mktemp /tmp/pdf2md-web.XXXXXX)"
install -m 0755 "$APP_DIR/pdf2md-web" "$BIN"
export PDF2MD_STATIC_DIR="${PDF2MD_STATIC_DIR:-$APP_DIR/static}"
exec "$BIN"
