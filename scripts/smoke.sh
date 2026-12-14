#!/usr/bin/env bash
# Run the packaged app the way App Service does and probe it.
#
#   bash scripts/smoke.sh out/pdf2md-web-<v>.zip
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: $0 <app-zip>" >&2; exit 1; }
ZIP="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT=18080
BASE="http://127.0.0.1:$PORT"
WORK="$(mktemp -d)"
PID=""

cleanup() {
  if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then kill "$PID" 2>/dev/null || true; wait "$PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "SMOKE FAIL: $*" >&2; [ -f "$WORK/server.log" ] && tail -n 30 "$WORK/server.log" >&2; exit 1; }

unzip -q "$ZIP" -d "$WORK/wwwroot"
EXPECTED="$(head -n1 "$WORK/wwwroot/VERSION")"

start() {  # start <auth-mode> [extra env...]
  local mode="$1"; shift
  env -u WEBSITE_AUTH_ENABLED PORT="$PORT" PDF2MD_AUTH_MODE="$mode" "$@" \
    bash "$WORK/wwwroot/startup.sh" >"$WORK/server.log" 2>&1 &
  PID=$!
  for _ in $(seq 1 60); do
    if curl -fsS "$BASE/healthz" >"$WORK/health.json" 2>/dev/null; then return 0; fi
    kill -0 "$PID" 2>/dev/null || fail "server exited during startup"
    sleep 0.5
  done
  fail "/healthz did not answer within 30 s"
}

stop() { kill "$PID" 2>/dev/null || true; wait "$PID" 2>/dev/null || true; PID=""; }

json() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

echo "== none mode"
start none
GOT="$(json 'd["version"]' <"$WORK/health.json")"
[ "$GOT" = "$EXPECTED" ] || fail "healthz version $GOT, expected $EXPECTED"
curl -fsS "$BASE/" | grep -q '<div id="app">' || fail "GET / does not serve the UI"
curl -sS -H 'X-Requested-With: XMLHttpRequest' \
  -F "file=@$ROOT/tests/corpus/basic_structure.pdf" "$BASE/api/convert" >"$WORK/convert.ndjson"
tail -n1 "$WORK/convert.ndjson" | python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
assert d["type"] == "done", d
assert d["ok"] is True, d
assert "# Annual Report" in d["markdown"], d["markdown"][:200]
' || fail "conversion did not end with a successful done line"
echo "   healthz, UI and conversion OK"
stop

echo "== easyauth mode without WEBSITE_AUTH_ENABLED (must fail closed)"
start easyauth
CODE="$(curl -sS -o "$WORK/me.json" -w '%{http_code}' "$BASE/api/me")"
[ "$CODE" = 503 ] || fail "/api/me returned $CODE, expected 503"
GOT="$(json 'd["error"]["code"]' <"$WORK/me.json")"
[ "$GOT" = auth_not_configured ] || fail "/api/me error $GOT"
CODE="$(curl -sS -o /dev/null -w '%{http_code}' "$BASE/healthz")"
[ "$CODE" = 200 ] || fail "/healthz returned $CODE in easyauth mode"
echo "   fails closed, healthz OK"
stop

echo "SMOKE OK ($EXPECTED)"
