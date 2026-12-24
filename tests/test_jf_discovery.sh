#!/usr/bin/env bash
# sf-jellyfin-discovery against the mock Jellyfin: answers "who is JellyfinServer?" with Jellyfin's id
# and name and the LAN address; ignores anything else; stays silent while Jellyfin is down.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill "${MOCK_PID:-0}" "${D_PID:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
PORT="$(python3 -c 'import socket; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
ask() { python3 - "$PORT" "$1" <<'PY'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(2)
s.sendto(sys.argv[2].encode(), ("127.0.0.1", int(sys.argv[1])))
try:
    print(s.recvfrom(2048)[0].decode())
except socket.timeout:
    print("TIMEOUT")
PY
}
start() { JF_ADDRESS="http://192.168.1.20:8096" JF_URL="$1" JF_PORT="$PORT" python3 "$HERE/media/sf-jellyfin-discovery" >"$T/d.log" 2>&1 & D_PID=$!
  for _ in $(seq 1 50); do grep -q answering "$T/d.log" 2>/dev/null && break; sleep 0.1; done; }

start "http://127.0.0.1:1"   # Jellyfin not there yet
[[ "$(ask 'who is JellyfinServer?')" == TIMEOUT ]] && ok "no answer while Jellyfin is down (no dead address handed out)" || bad "answered without Jellyfin"
kill "$D_PID"; wait "$D_PID" 2>/dev/null || true

python3 "$HERE/tests/mock_media.py" "$T/state.json" >"$T/mock.log" 2>&1 & MOCK_PID=$!
for _ in $(seq 1 50); do grep -q "mock ready" "$T/mock.log" 2>/dev/null && break; sleep 0.1; done
start "http://127.0.0.1:18096"
r="$(ask 'who is JellyfinServer?')"
jq -e '.Address == "http://192.168.1.20:8096" and .Id == "0123abcd" and .Name == "mock" and .EndpointAddress == null' <<<"$r" >/dev/null \
  && ok "answers with Jellyfin's id and name and the LAN address" || bad "reply: $r"
jq -e '.Id == "0123abcd"' <<<"$(ask 'Who is JellyfinServer?')" >/dev/null && ok "either capitalisation (the apps differ)" || bad "case"
[[ "$(ask 'hello')" == TIMEOUT ]] && ok "anything else: no answer" || bad "answered a stranger"
set +e; JF_ADDRESS="" JF_PORT="$PORT" python3 "$HERE/media/sf-jellyfin-discovery" >/dev/null 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && ok "refuses to start without JF_ADDRESS" || bad "started without an address"
[[ $fail -eq 0 ]] && echo "JF DISCOVERY TESTS PASSED" || { echo "JF DISCOVERY TESTS FAILED"; exit 1; }
