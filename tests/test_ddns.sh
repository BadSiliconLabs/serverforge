#!/usr/bin/env bash
# ddns: sf-ddns against a mock of the address services, DuckDNS and Cloudflare: updates only on a
# change (or daily), two services must agree, a private (CGNAT) address is refused, Cloudflare
# records are created then updated in place, and the token never appears on a command line.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill "${MOCK:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
cat >"$T/mock.py" <<'PY'
import json, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
S = {"ip1": "203.0.113.10", "ip2": "203.0.113.10", "duck": [], "records": [], "cf_calls": []}
def save(): json.dump(S, open(sys.argv[2], "w"))
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, obj):
        data = (obj if isinstance(obj, str) else json.dumps(obj)).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data); save()
    def handle_any(self, m):
        u = urllib.parse.urlparse(self.path); q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
        try: S.update(json.load(open(sys.argv[2] + ".set")))   # the test changes the addresses here
        except OSError: pass
        if u.path in ("/ip1", "/ip2"): return self.reply(200, S[u.path[1:]] + "\n")
        if u.path == "/duck/update":
            S["duck"].append(q); return self.reply(200, "OK" if q.get("token") == "duck-tok-123" else "KO")
        if not u.path.startswith("/cf/"): return self.reply(404, {})
        if self.headers.get("Authorization") != "Bearer cf-tok-456": return self.reply(403, {"success": False, "errors": [{"message": "bad token"}]})
        p = u.path[3:]; S["cf_calls"].append(m + " " + p)
        if p == "/zones": return self.reply(200, {"success": True, "result": [{"id": "z1"}] if q.get("name") == "example.com" else []})
        if p == "/zones/z1/dns_records" and m == "GET":
            return self.reply(200, {"success": True, "result": [r for r in S["records"] if r["name"] == q.get("name")]})
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        if p == "/zones/z1/dns_records" and m == "POST":
            body["id"] = "r%d" % (len(S["records"]) + 1); S["records"].append(body); return self.reply(200, {"success": True, "result": body})
        if p.startswith("/zones/z1/dns_records/") and m == "PATCH":
            for r in S["records"]:
                if r["id"] == p.rsplit("/", 1)[1]: r.update(body)
            return self.reply(200, {"success": True, "result": {}})
        return self.reply(404, {"success": False})
    do_GET = lambda self: self.handle_any("GET")
    do_POST = lambda self: self.handle_any("POST")
    do_PATCH = lambda self: self.handle_any("PATCH")
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 "$T/mock.py" "$PORT" "$T/state.json" & MOCK=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$PORT/ip1" >/dev/null 2>&1 && break; sleep 0.1; done
st() { jq -r "$1" "$T/state.json"; }
setips() { printf '{"ip1": "%s", "ip2": "%s"}' "$1" "$2" >"$T/state.json.set"; }
# curl, logging every command line: the token must never be on one
mkdir -p "$T/bin"; REAL_CURL="$(command -v curl)"
printf '#!/bin/sh\necho "$*" >>"%s/argv.log"\nexec %s "$@"\n' "$T" "$REAL_CURL" >"$T/bin/curl"; chmod +x "$T/bin/curl"
B="http://127.0.0.1:$PORT"
ddns() { # ENV_FILE [args]
  local e="$1"; shift
  PATH="$T/bin:$PATH" SF_DDNS_ENV="$e" SF_DDNS_STATE="$T/state-$(basename "$e")" DDNS_IP_URLS="$B/ip1 $B/ip2" "$HERE/ddns/sf-ddns" "$@"
}
printf 'DDNS_PROVIDER=duckdns\nDDNS_DOMAINS="myhome other.duckdns.org"\nDDNS_TOKEN=duck-tok-123\nDDNS_DUCK_URL=%s/duck/update\n' "$B" >"$T/duck.env"
printf 'DDNS_PROVIDER=cloudflare\nDDNS_DOMAINS="home.example.com"\nDDNS_TOKEN=cf-tok-456\nDDNS_CF_API=%s/cf\n' "$B" >"$T/cf.env"

echo "== DuckDNS"
ddns "$T/duck.env" >"$T/o1" 2>&1 || bad "first update failed: $(cat "$T/o1")"
[[ "$(st '.duck | length')" == 1 && "$(st '.duck[0].domains')" == "myhome,other" && "$(st '.duck[0].ip')" == 203.0.113.10 ]] && ok "both names, the address, one request" || bad "duck: $(st .duck)"
ddns "$T/duck.env" >/dev/null 2>&1; [[ "$(st '.duck | length')" == 1 ]] && ok "same address: nothing sent" || bad "sent again"
setips 198.51.100.7 198.51.100.7; ddns "$T/duck.env" >"$T/o2" 2>&1
[[ "$(st '.duck[-1].ip')" == 198.51.100.7 ]] && grep -q "was 203.0.113.10" "$T/o2" && ok "address changed: updated, and says from what" || bad "change: $(cat "$T/o2")"
setips 198.51.100.7 198.51.100.99; set +e; ddns "$T/duck.env" >"$T/o3" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "disagree" "$T/o3" && ok "two services disagreeing: no update, exit 1" || bad "disagreement: rc=$rc $(cat "$T/o3")"
setips 100.72.1.5 100.72.1.5; set +e; ddns "$T/duck.env" >"$T/o4" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "CGNAT" "$T/o4" && ok "a CGNAT address is refused with the reason" || bad "cgnat: $(cat "$T/o4")"
setips 198.51.100.7 198.51.100.7
sed 's/duck-tok-123/wrong-tok/' "$T/duck.env" >"$T/duck-bad.env"; set +e; ddns "$T/duck-bad.env" --force >"$T/o5" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "refused the update" "$T/o5" && ok "a wrong token fails, exit 1 (sf-health sees the failed unit)" || bad "bad token: $(cat "$T/o5")"

echo "== Cloudflare"
ddns "$T/cf.env" >"$T/c1" 2>&1 || bad "cloudflare failed: $(cat "$T/c1")"
[[ "$(st '.records | length')" == 1 && "$(st '.records[0].content')" == 198.51.100.7 && "$(st '.records[0].proxied')" == false ]] && ok "A record created in the right zone (found from the name)" || bad "cf: $(st .records)"
setips 192.0.2.44 192.0.2.44; ddns "$T/cf.env" >/dev/null 2>&1
[[ "$(st '.records | length')" == 1 && "$(st '.records[0].content')" == 192.0.2.44 ]] && grep -q 'PATCH /zones/z1/dns_records/r1' <<<"$(st '.cf_calls | join("\n")')" && ok "then updated in place, not duplicated" || bad "cf update: $(st .records)"
grep -q "home.example.com -> 192.0.2.44" <<<"$(ddns "$T/cf.env" --status)" && ok "--status: name, address, when" || bad "status"

! grep -qE 'duck-tok-123|cf-tok-456' "$T/argv.log" && ok "the tokens never appear on a command line" || bad "token on argv: $(grep -E 'tok' "$T/argv.log")"

echo "== the module"
R="$T/root"; mkdir -p "$R"
run_ddns() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=ddns DDNS_ROOT="$R" DDNS_STATE="$T/mstate"
  export DDNS_IP_URLS="$B/ip1 $B/ip2" DDNS_DUCK_URL="$B/duck/update" DDNS_CF_API="$B/cf"
  for kv in "$@"; do export "${kv?}"; done
  printf '#!/bin/sh\nexit 0\n' >"$T/bin/dpkg"; chmod +x "$T/bin/dpkg"
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  # shellcheck disable=SC1091
  . "$HERE/modules/ddns.sh"
  module_ddns
)
# the module runs the installed script, which reads the URLs from the env file: point them at the mock
set +e; run_ddns DDNS_PROVIDER=duckdns DDNS_DOMAINS=myhome DDNS_TOKEN=duck-tok-123 >"$T/m1" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "module run failed: $(tail -3 "$T/m1")"
[[ "$(stat -c %a "$R/etc/serverforge/ddns/ddns.env")" == 600 ]] && grep -q '^DDNS_TOKEN=duck-tok-123$' "$R/etc/serverforge/ddns/ddns.env" && ok "token kept root-only (0600)" || bad "env file"
grep -q 'OnUnitActiveSec=5min' "$R/etc/systemd/system/sf-ddns.timer" && [[ -x "$R/usr/local/sbin/sf-ddns" ]] && ok "script and 5-minute timer installed" || bad "timer/script"
set +e; run_ddns DDNS_PROVIDER=noip DDNS_DOMAINS=x DDNS_TOKEN=t >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "unknown provider refused" || bad "noip accepted"
set +e; run_ddns DDNS_PROVIDER=cloudflare DDNS_DOMAINS=home DDNS_TOKEN=t >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "cloudflare name without its zone refused" || bad "bare cf name"
[[ $fail -eq 0 ]] && echo "DDNS TESTS PASSED" || { echo "DDNS TESTS FAILED"; exit 1; }
