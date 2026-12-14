#!/usr/bin/env bash
# Build the App Service zip and the Azure Cloud Shell bundle.
#
#   bash scripts/package.sh <version> [--skip-frontend]
#
# Outputs (under out/):
#   pdf2md-web-<v>.zip             app zip: pdf2md-web, startup.sh, static/, VERSION
#   pdf2md-web-<v>-cloudshell.zip  bundle: app/, scripts/, README-DEPLOY.md, SHA256SUMS.txt
#   SHA256SUMS.txt                 checksums of both zips
set -euo pipefail

usage() { echo "usage: $0 <version> [--skip-frontend]" >&2; exit 1; }
[ $# -ge 1 ] || usage
VERSION="$1"; shift
SKIP_FRONTEND=0
for arg in "$@"; do
  case "$arg" in
    --skip-frontend) SKIP_FRONTEND=1 ;;
    *) usage ;;
  esac
done
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "error: version '$VERSION' is not MAJOR.MINOR.PATCH[-PRERELEASE]" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
TARGET=x86_64-unknown-linux-musl
COMMIT="${GITHUB_SHA:-$(git rev-parse --short=12 HEAD 2>/dev/null || echo dev)}"

if [ "$SKIP_FRONTEND" -eq 0 ]; then
  npm ci
  npm run build
fi
[ -f dist/index.html ] || { echo "error: dist/index.html missing; build the frontend first" >&2; exit 1; }

# The binary reports this version on /healthz and /api/me (see build.rs).
PDF2MD_VERSION="$VERSION" CC_x86_64_unknown_linux_musl=musl-gcc \
  cargo build --release --locked --target "$TARGET" -p pdf2md-web
BIN="target/$TARGET/release/pdf2md-web"

DESC="$(file -b "$BIN")"
case "$DESC" in
  *"statically linked"* | *"static-pie linked"*) echo "static binary: $DESC" ;;
  *) echo "error: $BIN is not statically linked: $DESC" >&2; exit 1 ;;
esac

rm -rf out/stage out/bundle
mkdir -p out/stage out/bundle/app out/bundle/scripts
APP_ZIP="pdf2md-web-$VERSION.zip"
BUNDLE_ZIP="pdf2md-web-$VERSION-cloudshell.zip"
rm -f "out/$APP_ZIP" "out/$BUNDLE_ZIP" out/SHA256SUMS.txt

# App zip: files at the zip root, no top-level folder.
cp "$BIN" out/stage/pdf2md-web
cp deploy/app/startup.sh out/stage/startup.sh
cp -R dist out/stage/static
printf '%s\n%s\n' "$VERSION" "$COMMIT" > out/stage/VERSION
(cd out/stage && zip -q -r -X -9 "../$APP_ZIP" .)

# Cloud Shell bundle.
cp "out/$APP_ZIP" out/bundle/app/
(cd deploy/cloudshell && tar --exclude=README-DEPLOY.md -cf - .) | tar -xf - -C out/bundle/scripts
cp deploy/cloudshell/README-DEPLOY.md out/bundle/README-DEPLOY.md
(cd out/bundle/app && sha256sum "$APP_ZIP") > out/bundle/SHA256SUMS.txt
(cd out/bundle && zip -q -r -X -9 "../$BUNDLE_ZIP" .)

(cd out && sha256sum "$APP_ZIP" "$BUNDLE_ZIP" > SHA256SUMS.txt)
echo "built:"
ls -lh "out/$APP_ZIP" "out/$BUNDLE_ZIP" | awk '{print "  " $5 "  " $9}'
cat out/SHA256SUMS.txt
