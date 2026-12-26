#!/usr/bin/env bash
# cftunnel in a scratch dir: the token kept root-only and out of the compose file and every command
# line, cloudflared with host networking, the connection read from its metrics, bad tokens refused,
# and the manual steps listing each app's local address.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mkdir -p "$T/bin"
printf '#!/bin/sh\necho "docker $*" >>"%s/calls.log"\n' "$T" >"$T/bin/docker"
# cloudflared's metrics: connected with 4 connections
printf '#!/bin/sh\ncase "$*" in *20241/ready*) printf "{\\"status\\":200,\\"readyConnections\\":4}\\n200" ;; *) exit 7 ;; esac\n' >"$T/bin/curl"
chmod +x "$T/bin/"*
TOK="eyJhIjoiYWNjb3VudGlkMTIzIiwidCI6InR1bm5lbGlkNDU2IiwicyI6InNlY3JldDc4OSJ9"
run_cf() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=cftunnel
  export CFTUNNEL_DIR="$T/cf" CFTUNNEL_ETC="$T/etc" CFTUNNEL_DOCKER="$T/bin/docker" CFTUNNEL_SLEEP=0 CFTUNNEL_WAIT=2
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"
  # shellcheck disable=SC1091
  . "$HERE/modules/cftunnel.sh"
  module_cftunnel
)
set +e; run_cf CFTUNNEL_TOKEN="$TOK" >"$T/r1.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] && grep -q "connected (4 connection" "$T/r1.log" && ok "started; connected per cloudflared's /ready (Cloudflare accepted the tunnel)" || { bad "run: rc=$rc"; tail -3 "$T/r1.log"; }
[[ "$(stat -c %a "$T/etc/token.env")" == 600 ]] && grep -qx "TUNNEL_TOKEN=$TOK" "$T/etc/token.env" && ok "token root-only (0600)" || bad "token file"
! grep -q "$TOK" "$T/cf/compose.yaml" "$T/calls.log" && ok "token never in the compose file or a command line" || bad "token leaked"
grep -q 'network_mode: host' "$T/cf/compose.yaml" && grep -q 'image: cloudflare/cloudflared:2026' "$T/cf/compose.yaml" && grep -q "env_file: \[\"$T/etc/token.env\"\]" "$T/cf/compose.yaml" \
  && ok "pinned cloudflared, host networking (reaches 127.0.0.1), token from the root-only file" || bad "compose: $(cat "$T/cf/compose.yaml")"
set +e; run_cf >"$T/r2.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] && ok "second run: the token on the server is reused" || bad "re-run without token"
rm -f "$T/etc/token.env"; set +e; run_cf CFTUNNEL_TOKEN="short" >/dev/null 2>&1; r1=$?; run_cf >/dev/null 2>&1; r2=$?; set -e
[[ $r1 -ne 0 && $r2 -ne 0 ]] && ok "a malformed token, and none at all, refused" || bad "validation"
printf '#!/bin/sh\nprintf "{\\"status\\":503,\\"readyConnections\\":0}\\n503"\n' >"$T/bin/curl"   # running, but Cloudflare refuses the tunnel (a bad token)
set +e; run_cf CFTUNNEL_TOKEN="$TOK" >"$T/r3.log" 2>&1; rc=$?; set -e

[[ $rc -ne 0 ]] && grep -q "not connected" "$T/r3.log" && ok "no connection to Cloudflare: fails and says where to look" || bad "not connected case"
steps="$( . "$HERE/lib/common.sh"; . "$HERE/lib/steps.sh"; MEDIA_SERVICES="jellyfin,sonarr"; MODULES="media,photos,cftunnel"; step_note() { cat; }; steps_cftunnel )"
grep -q 'jellyfin  http://127.0.0.1:8096' <<<"$steps" && grep -q 'photos  http://127.0.0.1:2283' <<<"$steps" && grep -q 'Cloudflare Access' <<<"$steps" && ok "steps: each app's local address, and Access for the rest" || bad "steps: $steps"

echo "== public hostnames through Cloudflare's API (CFTUNNEL_HOSTS)"
APIPORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
cat >"$T/cfapi.py" <<'EOS'
import json, re, sys, http.server, urllib.parse
log = open(sys.argv[2], "a"); TOKEN = "Bearer " + sys.argv[3]
REC = {"r0": {"id": "r0", "type": "A", "name": "taken.example.com", "content": "203.0.113.5"}}
CONF = {}
class H(http.server.BaseHTTPRequestHandler):
    def out(self, obj, ok=True):
        b = json.dumps(dict(obj, success=ok, errors=[] if ok else [{"message": "denied"}])).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def go(self, m):
        u = urllib.parse.urlparse(self.path); q = urllib.parse.parse_qs(u.query)
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        log.write(f"{m} {u.path}{'?' + u.query if u.query else ''} {body}\n"); log.flush()
        if self.headers.get("Authorization") != TOKEN: return self.out({"result": None}, False)
        if m == "PUT" and u.path == "/accounts/accountid123/cfd_tunnel/tunnelid456/configurations":
            CONF["c"] = json.loads(body); return self.out({"result": CONF["c"]})
        if u.path == "/zones": return self.out({"result": [{"id": "z1", "name": "example.com"}] if q.get("name") == ["example.com"] else []})
        if u.path == "/zones/z1/dns_records" and m == "GET": return self.out({"result": [r for r in REC.values() if r["name"] == q["name"][0]]})
        if u.path == "/zones/z1/dns_records" and m == "POST":
            d = json.loads(body); i = "r%d" % (len(REC) + 1); REC[i] = dict(d, id=i); return self.out({"result": REC[i]})
        mm = re.fullmatch(r"/zones/z1/dns_records/(\w+)", u.path)
        if mm and m == "DELETE": REC.pop(mm.group(1), None); return self.out({"result": {"id": mm.group(1)}})
        return self.out({"result": None}, False)
    def do_GET(self): self.go("GET")
    def do_PUT(self): self.go("PUT")
    def do_POST(self): self.go("POST")
    def do_DELETE(self): self.go("DELETE")
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOS
APITOK="cfapitoken_0123456789abcdefghijklmnop"
python3 "$T/cfapi.py" "$APIPORT" "$T/api.log" "$APITOK" & API=$!
trap 'kill "$API" 2>/dev/null || true; rm -rf "$T"' EXIT
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$APIPORT/" && break; sleep 0.1; done
REALCURL="$(PATH="${PATH#"$T/bin:"}" command -v curl)"
printf '#!/bin/sh\ncase "$*" in *20241/ready*) printf "{\\"status\\":200,\\"readyConnections\\":4}\\n200" ;; *) exec "%s" "$@" ;; esac\n' "$REALCURL" >"$T/bin/curl"
cf() { set +e; run_cf CFTUNNEL_TOKEN="$TOK" CFTUNNEL_API="http://127.0.0.1:$APIPORT" CFTUNNEL_API_TOKEN="$APITOK" CFTUNNEL_ZONE=example.com MODULES="media,cftunnel" MEDIA_SERVICES="jellyfin,jellyseerr,sonarr" "$@" >"$T/h.log" 2>&1; rc=$?; set -e; }
: >"$T/api.log"; cf CFTUNNEL_HOSTS="jellyfin=watch.example.com jellyseerr taken=t.example.com"
[[ $rc -ne 0 ]] && grep -q "'taken' is not an app this config runs" "$T/h.log" && [[ ! -s "$T/api.log" ]] && ok "an app this config does not run: refused before anything is published" || bad "unknown app: rc=$rc $(tail -2 "$T/h.log")"
cf CFTUNNEL_HOSTS="jellyfin=watch.example.com jellyseerr"
put="$(grep '^PUT /accounts/accountid123/cfd_tunnel/tunnelid456/configurations' "$T/api.log" | tail -1 | cut -d' ' -f3-)"
[[ $rc -eq 0 ]] && jq -e '.config.ingress == [{"hostname":"watch.example.com","service":"http://127.0.0.1:8096"},{"hostname":"jellyseerr.example.com","service":"http://127.0.0.1:5055"},{"service":"http_status:404"}]' <<<"$put" >/dev/null \
  && ok "the tunnel's hostnames: exactly these, to the apps on 127.0.0.1, everything else 404 (account and tunnel from the token)" || bad "ingress: rc=$rc $put $(tail -3 "$T/h.log")"
grep -q '^POST /zones/z1/dns_records {"type":"CNAME","name":"watch.example.com","content":"tunnelid456.cfargotunnel.com","proxied":true' "$T/api.log" && grep -q '"name":"jellyseerr.example.com"' "$T/api.log" \
  && ok "DNS: a proxied CNAME to the tunnel for each" || bad "dns: $(grep POST "$T/api.log")"
! grep -q "$APITOK" "$T/h.log" "$T/calls.log" 2>/dev/null && ok "the API token: in a header from a 0600 file, never printed or on a command line" || bad "api token leaked"
: >"$T/api.log"; cf CFTUNNEL_HOSTS="jellyfin=watch.example.com"
[[ $rc -eq 0 ]] && ! grep -q '^POST' "$T/api.log" && grep -q '^DELETE /zones/z1/dns_records/' "$T/api.log" && grep -q 'unpublished https://jellyseerr.example.com' "$T/h.log" \
  && ok "again: nothing created twice; jellyseerr taken out: its record (ours) removed" || bad "second run: $(cat "$T/api.log")"
: >"$T/api.log"; cf CFTUNNEL_HOSTS="jellyfin=taken.example.com"
[[ $rc -eq 0 ]] && ! grep -q '^POST\|^DELETE /zones/z1/dns_records/r0' "$T/api.log" && grep -q "taken.example.com already has a DNS record (A 203.0.113.5): left as it is" "$T/h.log" \
  && ok "a hostname with a record of its own: never overwritten, and said so" || bad "taken: $(cat "$T/api.log") $(tail -2 "$T/h.log")"
cf CFTUNNEL_HOSTS="jellyfin=watch.example.com" CFTUNNEL_API_TOKEN="cfapitoken_wrong_000000000000000000000"
[[ $rc -ne 0 ]] && grep -q "Cloudflare API PUT /accounts/accountid123/cfd_tunnel/tunnelid456/configurations: denied" "$T/h.log" && ok "a token Cloudflare refuses: the run fails with Cloudflare's reason" || bad "bad token: $(tail -2 "$T/h.log")"
printf 'watch.example.com z1\n' >"$T/hostsf/hosts" 2>/dev/null || { mkdir -p "$T/hostsf"; printf 'watch.example.com z1\n' >"$T/hostsf/hosts"; }
steps="$( . "$HERE/lib/common.sh"; . "$HERE/lib/steps.sh"; CFTUNNEL_HOSTS="jellyfin=watch.example.com"; CFTUNNEL_ETC="$T/hostsf"; MODULES="media,cftunnel"; step_note() { cat; }; steps_cftunnel )"
grep -q 'https://watch.example.com' <<<"$steps" && ! grep -q 'add a name per app' <<<"$steps" && ok "steps with CFTUNNEL_HOSTS: the public addresses, nothing to add by hand" || bad "hosts steps: $steps"
[[ $fail -eq 0 ]] && echo "CFTUNNEL TESTS PASSED" || { echo "CFTUNNEL TESTS FAILED"; exit 1; }
