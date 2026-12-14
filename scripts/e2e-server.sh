#!/usr/bin/env bash
# Start the packaged app for Playwright.
#
#   bash scripts/e2e-server.sh <port> <none|easyauth>
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: $0 <port> <none|easyauth>" >&2; exit 1; }
PORT="$1"; MODE="$2"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
shopt -s nullglob
ZIPS=()
for z in "$ROOT"/out/pdf2md-web-*.zip; do
  case "$z" in *-cloudshell.zip) ;; *) ZIPS+=("$z") ;; esac
done
[ ${#ZIPS[@]} -eq 1 ] || { echo "expected exactly one out/pdf2md-web-<v>.zip, found ${#ZIPS[@]}; run scripts/package.sh" >&2; exit 1; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unzip -q "${ZIPS[0]}" -d "$WORK"
export PORT PDF2MD_AUTH_MODE="$MODE" PDF2MD_MAX_UPLOAD_BYTES=2000000 PDF2MD_BIND=127.0.0.1
unset WEBSITE_AUTH_ENABLED
if [ "$MODE" = easyauth ]; then export WEBSITE_AUTH_ENABLED=True; fi
# Not exec: the trap must clean the temp dir when Playwright stops the server.
bash "$WORK/startup.sh" &
CHILD=$!
trap 'kill "$CHILD" 2>/dev/null || true; wait "$CHILD" 2>/dev/null || true; rm -rf "$WORK"' EXIT INT TERM
wait "$CHILD"
