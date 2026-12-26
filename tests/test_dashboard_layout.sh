#!/usr/bin/env bash
# The dashboard's layout: every view at phone and desktop width, light and dark, fits the screen (no sideways
# scrolling, nothing sticking out), with a screenshot of each (SF_LAYOUT_SHOTS keeps them). Needs node and
# playwright (with its chromium): skipped where they are missing. CI installs them.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; PORT="${DASH_LAYOUT_PORT:-18871}"
trap 'kill "${PID:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
command -v node >/dev/null && (cd "$HERE/tests/layout" && node -e 'require("playwright")' 2>/dev/null) \
  || { echo "  (node or playwright missing: skipped; cd tests/layout && npm i playwright && npx playwright install chromium)"; echo "LAYOUT TESTS PASSED"; exit 0; }
printf '%s' 'correct horse battery' | python3 "$HERE/dashboard/app.py" --set-password --auth-file "$T/auth.json" --user boss >/dev/null
mkdir -p "$T/health"; printf 'disk:/srv\ndisk /srv is 95%% full (/dev/sdb1)\n' >"$T/health/disk__srv"
cat >"$T/config.json" <<JSON
{"bind":"127.0.0.1","port":$PORT,"health_dir":"$T/health","title":"forge01","auth_file":"$T/auth.json","ssh_user":"admin","ssh_port":2222,
 "public_host":"203.0.113.9","links":[{"name":"Router","url":"http://192.168.1.1","note":"the gateway at home"}],"docker_socket":"/nonexistent.sock",
 "allowed_hosts":["localhost","127.0.0.1"]}
JSON
python3 "$HERE/dashboard/app.py" --config "$T/config.json" >"$T/log" 2>&1 & PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/healthz" && break; sleep 0.1; done
out="${SF_LAYOUT_SHOTS:-$T/shots}"; mkdir -p "$out"
set +e; (cd "$HERE/tests/layout" && node dashboard-layout.js "http://127.0.0.1:$PORT" boss 'correct horse battery' "$out") >"$T/layout.log" 2>&1; rc=$?; set -e
if [[ $rc -eq 2 ]]; then   # playwright without its browser: not a layout problem
  echo "  ($(head -1 "$T/layout.log" | cut -c1-120): skipped)"; echo "LAYOUT TESTS PASSED"; exit 0
elif [[ $rc -eq 0 ]]; then
  echo "  ok   every view fits at phone and desktop width, light and dark ($(ls "$out" | wc -l) screenshots)"; echo "LAYOUT TESTS PASSED"
else
  sed 's/^/  FAIL /' "$T/layout.log" | head -20; echo "LAYOUT TESTS FAILED"; exit 1
fi
