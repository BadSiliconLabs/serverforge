#!/usr/bin/env bash
# modules/dns.sh against a small mock of AdGuard Home's API: first-run admin, encrypted upstreams,
# local names (added, kept, moved when the address changes), the compose file (LAN/VPN only), the
# Caddy sites for HTTPS at home.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill "${MOCK:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
cat >"$T/mock.py" <<'PY'
import base64, json, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
S = {"configured": False, "user": None, "pw": None, "dns": None, "rewrites": [{"domain": "nas.example", "answer": "192.168.1.5"}], "adds": 0}
class H(BaseHTTPRequestHandler):
    def reply(self, code, obj=None):
        data = json.dumps(obj).encode() if obj is not None else b""
        self.send_response(code); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
        json.dump(S, open(sys.argv[2], "w"))
    def authed(self):
        a = self.headers.get("Authorization") or ""
        return a.startswith("Basic ") and base64.b64decode(a[6:]).decode() == f"{S['user']}:{S['pw']}"
    def do_GET(self):
        if self.path == "/": return self.reply(200, {})
        if self.path == "/control/install/get_addresses": return self.reply(404 if S["configured"] else 200, {})
        if not self.authed(): return self.reply(401, {})
        if self.path == "/control/rewrite/list": return self.reply(200, S["rewrites"])
        return self.reply(404, {})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        if self.path == "/control/install/configure":
            if S["configured"]: return self.reply(403, {})
            S["configured"], S["user"], S["pw"] = True, body["username"], body["password"]; return self.reply(200, {})
        if not self.authed(): return self.reply(401, {})
        if self.path == "/control/dns_config": S["dns"] = body; return self.reply(200, {})
        if self.path == "/control/rewrite/add": S["rewrites"].append(body); S["adds"] += 1; return self.reply(200, {})
        if self.path == "/control/rewrite/delete": S["rewrites"] = [r for r in S["rewrites"] if r != body]; return self.reply(200, {})
        return self.reply(404, {})
    def log_message(self, *a): pass
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 "$T/mock.py" "$PORT" "$T/state.json" & MOCK=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$PORT/" >/dev/null 2>&1 && break; sleep 0.1; done
mkdir -p "$T/bin" "$T/caddy/conf.d"
printf '#!/bin/sh\necho "docker $*" >>"%s/calls.log"\n' "$T" >"$T/bin/docker"
printf '#!/bin/sh\nexit 0\n' >"$T/bin/caddy"; printf '#!/bin/sh\nexit 0\n' >"$T/bin/systemctl"
cat >"$T/bin/ip" <<'EOS'
#!/usr/bin/env bash
case "$*" in *"route get"*) echo "1.1.1.1 via 192.168.1.1 dev eth0 src ${LANIP:-192.168.1.20} uid 0" ;; *) exit 0 ;; esac
EOS
chmod +x "$T/bin/"*
printf 'import %s/caddy/conf.d/*.caddy\n' "$T" >"$T/caddy/Caddyfile"
st() { jq -r "$1" "$T/state.json"; }
run_dns() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=dns
  export DNS_DIR="$T/adguard" DNS_ETC="$T/etc" DNS_API="http://127.0.0.1:$PORT" DNS_DOCKER="$T/bin/docker" DNS_WAIT=5 DNS_SLEEP=0 CADDY_DIR="$T/caddy"
  export MODULES="base,docker,media,photos,dns" MEDIA_SERVICES="jellyfin,sonarr,navidrome"
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"
  # shellcheck disable=SC1091
  . "$HERE/modules/dns.sh"
  module_dns
)

echo "== first run"
set +e; run_dns >"$T/r1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "first run failed"; tail "$T/r1.log"; }
[[ "$(st .configured)" == true && "$(st .user)" == admin && "$(st .pw)" == "$(cat "$T/etc/admin-password")" ]] && ok "admin created with a generated password (root-only file)" || bad "setup: $(cat "$T/state.json")"
[[ "$(stat -c %a "$T/etc/admin-password")" == 600 ]] && ok "password file 0600" || bad "password mode"
[[ "$(st '.dns.upstream_dns | join(" ")')" == "https://dns.quad9.net/dns-query https://cloudflare-dns.com/dns-query" ]] && ok "encrypted upstreams (DNS-over-HTTPS)" || bad "upstreams: $(st .dns)"
nonames=""
for n in jellyfin sonarr navidrome photos dns; do
  [[ "$(st "[.rewrites[] | select(.domain == \"$n.home.arpa\" and .answer == \"192.168.1.20\")] | length")" == 1 ]] || nonames+=" $n"
done
[[ -z "$nonames" ]] && ok "local names for the apps in this config: jellyfin sonarr navidrome photos dns" || bad "no local name for:$nonames"
[[ "$(st '[.rewrites[] | select(.domain | test("radarr|qbittorrent"))] | length')" == 0 ]] && ok "no names for apps that are not there" || bad "extra names"
[[ "$(st '[.rewrites[] | select(.domain == "nas.example")] | length')" == 1 ]] && ok "your own rewrites are kept" || bad "own rewrite lost"
grep -q 'ports: \["192.168.1.20:53:53/udp", "192.168.1.20:53:53/tcp", "127.0.0.1:3000:3000"\]' "$T/adguard/compose.yaml" && ok "DNS on the LAN address only, admin UI on localhost" || bad "compose ports: $(grep ports "$T/adguard/compose.yaml")"
adds="$(st .adds)"
set +e; run_dns >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "second run failed"
[[ "$(st .adds)" == "$adds" ]] && ok "second run: nothing added again" || bad "names added twice"
LANIP=192.168.1.77 run_dns >/dev/null 2>&1 || bad "new address run failed"
[[ "$(st '[.rewrites[] | select(.domain == "jellyfin.home.arpa")] | map(.answer)')" == '[
  "192.168.1.77"
]' ]] && ok "a new server address moves the names (old answers removed)" || bad "names after move: $(st '.rewrites')"

echo "== names follow the config, also when -m runs only dns"
set +e; run_dns MODULES="dns" SF_CONFIG_MODULES="base,media,dns" MEDIA_SERVICES="jellyfin,radarr" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "-m dns run failed"
[[ "$(st '[.rewrites[] | select(.domain == "radarr.home.arpa")] | length')" == 1 ]] && ok "radarr named from the config's modules" || bad "-m dns lost the media apps"

echo "== HTTPS at home"
set +e; run_dns LOCAL_HTTPS=yes DNS_DOMAIN=home >"$T/r4.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "LOCAL_HTTPS run failed"; tail "$T/r4.log"; }
f="$T/caddy/conf.d/local-names.caddy"
grep -q '^jellyfin.home {' "$f" && grep -q 'tls internal' "$f" && grep -q 'reverse_proxy 127.0.0.1:8096' "$f" && ok "Caddy: jellyfin.home over HTTPS, local certificate" || bad "caddy site: $(cat "$f" 2>/dev/null)"
grep -q '^http://ca.home {' "$f" && grep -q 'rewrite \* /root.crt' "$f" && ok "root certificate offered at http://ca.home" || bad "ca site"
[[ "$(st '[.rewrites[] | select(.domain == "ca.home")] | length')" == 1 ]] && ok "ca.home resolves" || bad "no ca name"
set +e; run_dns LOCAL_HTTPS=yes DNS_DOMAIN=home SF_CONFIG_MODULES="base,media,dashboard,dns" DNS_DASH_SECRET="$T/dash/proxy_secret" >"$T/r4d.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "dashboard name run failed"; tail "$T/r4d.log"; }
dsite="$(sed -n '/^dashboard.home {/,/^}/p' "$f")"
grep -q 'reverse_proxy 127.0.0.1:8880 {' <<<"$dsite" && grep -q "header_up X-Serverforge-Proxy \"$(cat "$T/dash/proxy_secret")\"" <<<"$dsite" \
  && [[ "$(stat -c %a "$T/dash/proxy_secret")" == 600 && "$(stat -c %a "$f")" == 640 ]] && [[ "$(st '[.rewrites[] | select(.domain == "dashboard.home")] | length')" == 1 ]] \
  && ok "dashboard.home: its name, and Caddy proves itself with the dashboard's secret (site file 0640)" || bad "dashboard site: $dsite"
run_dns >/dev/null 2>&1
[[ ! -e "$f" ]] && ok "LOCAL_HTTPS off again: the sites are removed" || bad "sites kept"

echo "== with single sign-on (sso module)"
set +e; run_dns LOCAL_HTTPS=yes DNS_DOMAIN=home.lan SF_CONFIG_MODULES="base,media,photos,sso,dns" >"$T/r5.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "sso run failed"; tail "$T/r5.log"; }
sonarr_site="$(sed -n '/^sonarr.home.lan {/,/^}/p' "$f")"; jf_site="$(sed -n '/^jellyfin.home.lan {/,/^}/p' "$f")"
grep -q 'forward_auth 127.0.0.1:9091' <<<"$sonarr_site" && grep -q 'uri /api/authz/forward-auth' <<<"$sonarr_site" && ok "sonarr asks Authelia first" || bad "sonarr site: $sonarr_site"
! grep -q forward_auth <<<"$jf_site" && ok "jellyfin does not (its apps)" || bad "jellyfin behind sso"
grep -q '^auth.home.lan {' "$f" && [[ "$(st '[.rewrites[] | select(.domain == "auth.home.lan")] | length')" == 1 ]] && ok "login portal auth.home.lan, with its name" || bad "auth site/name"
[[ "$(st '[.rewrites[] | select(.domain | endswith(".home"))] | length')" == 0 ]] && ok "names under the old domain removed (DNS_DOMAIN changed)" || bad "stale names: $(st '[.rewrites[].domain]')"
set +e; run_dns LOCAL_HTTPS=yes DNS_DOMAIN=home.lan DASH_AUTH=sso SF_CONFIG_MODULES="base,media,dashboard,sso,dns" DNS_DASH_SECRET="$T/dash/proxy_secret" >"$T/r5d.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] || { bad "dashboard sso run failed"; tail "$T/r5d.log"; }
dsite="$(sed -n '/^dashboard.home.lan {/,/^}/p' "$f")"
grep -q 'forward_auth 127.0.0.1:9091' <<<"$dsite" && grep -q 'copy_headers Remote-User' <<<"$dsite" && grep -q "header_up X-Serverforge-SSO \"$(cat "$T/dash/sso_secret")\"" <<<"$dsite" \
  && [[ "$(stat -c %a "$T/dash/sso_secret")" == 600 ]] && ok "DASH_AUTH=sso: the dashboard's home site asks Authelia first, then hands on the user with its own secret" || bad "dashboard sso site: $dsite"
set +e; run_dns LOCAL_HTTPS=yes DNS_DOMAIN=home.lan SF_CONFIG_MODULES="base,media,dashboard,sso,dns" DNS_DASH_SECRET="$T/dash/proxy_secret" >/dev/null 2>&1; set -e
dsite="$(sed -n '/^dashboard.home.lan {/,/^}/p' "$f")"
! grep -q 'X-Serverforge-SSO' <<<"$dsite" && ! grep -q forward_auth <<<"$dsite" && ok "DASH_AUTH=password: no Authelia, no user handed on" || bad "password dashboard site: $dsite"
set +e; run_dns LOCAL_HTTPS=yes SF_CONFIG_MODULES="media,sso,dns" >"$T/r6.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "browsers accept cookies for" "$T/r6.log" && ok "sso with home.arpa refused up front" || bad "home.arpa + sso accepted"

[[ $fail -eq 0 ]] && echo "DNS TESTS PASSED" || { echo "DNS TESTS FAILED"; exit 1; }
