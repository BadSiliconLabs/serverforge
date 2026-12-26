#!/usr/bin/env bash
# Starts the real dashboard on a free port and checks auth, APIs, hardening and rate limiting.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; PORT="${DASH_TEST_PORT:-18880}"
trap 'kill "${PID:-0}" "${FAKE:-0}" "${PID2:-0}" "${SNAP:-0}" "${DOCK:-0}" "${ML:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()   { echo "  ok   $1"; }
bad()  { echo "  FAIL $1"; fail=1; }
expect() { # description actual expected
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi
}

printf '%s' 'correct horse battery' | python3 "$HERE/dashboard/app.py" --set-password --auth-file "$T/auth.json" --user boss >/dev/null
[[ "$(stat -c %a "$T/auth.json")" == "600" ]] && ok "auth file is 0600" || bad "auth file perms"
grep -q 'correct horse' "$T/auth.json" && bad "password stored in clear text" || ok "password is hashed, not stored"
printf '%s' 'short' | python3 "$HERE/dashboard/app.py" --set-password --auth-file "$T/x.json" >/dev/null 2>&1 && bad "accepted a short password" || ok "short passwords are rejected"

# what the other modules leave for the dashboard: GPU, connections, health problems, the library API
mkdir -p "$T/health"
printf '%s' '{"model":"Intel Arrow Lake-S","vendor":"intel","method":"qsv","encode":["h264","hevc","av1"],"reboot_pending":true}' >"$T/gpu.json"
printf 'LINKS=lan=lo\\ wan=nonexist9\nEXPOSE=jellyfin=8096:lan,wan\n' >"$T/links.env"
printf 'disk:/srv\ndisk /srv is 95%% full (/dev/sdb1)\n' >"$T/health/disk__srv"; printf '2026-12-24\n' >"$T/health/digest-day"
MLPORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
python3 -c 'import http.server,sys,json
W=[]
class H(http.server.BaseHTTPRequestHandler):
    def out(self, code, obj):
        b=json.dumps(obj).encode(); self.send_response(code); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        if self.path == "/api/wanted": return self.out(200, W)
        if self.path.startswith("/api/franchise"): return self.out(200, {"name": "MCU", "items": [{"title": "Iron Man", "poster": "https://image.tmdb.org/t/p/w185/im.jpg"}]})
        self.out(200, {"total":12,"by_kind":{"movie":2,"episode":10},"shows":1,"size_bytes":5e9,"hours":9.5,"hdr":1})
    def do_POST(self):
        d=json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        W.append(dict(d, status="added", note="radarr is searching")); self.out(201, {"wanted": W[-1], "sync": []})
    def log_message(self,*a): pass
http.server.HTTPServer(("127.0.0.1",int(sys.argv[1])),H).serve_forever()' "$MLPORT" & ML=$!

cat >"$T/config.json" <<JSON
{"bind":"127.0.0.1","port":$PORT,"gpu_json":"$T/gpu.json","links_env":"$T/links.env","health_dir":"$T/health","medialib_url":"http://127.0.0.1:$MLPORT/api/stats","title":"Test <b>Box</b>","auth_file":"$T/auth.json","ssh_user":"boss","ssh_port":2222,"public_host":"203.0.113.9",
 "names":{"$PORT":"Dashboard"},"links":[{"name":"Router","url":"http://192.168.1.1","note":"gateway"}],"docker_socket":"/nonexistent.sock",
 "allowed_hosts":["localhost","127.0.0.1","::1"], "audit_file":"$T/audit.jsonl", "sso_secret":"sso-s3cret-xyz", "sso_logout":"https://auth.home.lan/logout"}
JSON
python3 "$HERE/dashboard/app.py" --config "$T/config.json" >"$T/log" 2>&1 &
PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/healthz" && break; sleep 0.1; done
U="http://127.0.0.1:$PORT"
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

expect "healthz is open"                         "$(code "$U/healthz")" 200
expect "/ redirects to login when signed out"   "$(code "$U/")" 303
expect "api is 401 when signed out"              "$(code "$U/api/live")" 401
expect "app.js is NOT public"                    "$(code "$U/static/app.js")" 303
expect "style.css is public (login page needs it)" "$(code "$U/static/style.css")" 200
expect "the headings' font is public too (sign-in page)" "$(curl -s -o /dev/null -w '%{http_code} %{content_type}' "$U/static/space-grotesk.ttf")" "200 font/ttf"
m="$(curl -s -D "$T/mh" "$U/static/manifest.webmanifest")"
jq -e '.start_url == "/" and .display == "standalone" and (.icons | map(.purpose) | index("maskable") != null)' <<<"$m" >/dev/null && grep -qi "content-type: application/manifest+json" "$T/mh" \
  && ok "installable: the manifest (standalone, a maskable icon), public" || bad "manifest: $m"
expect "the icons and the offline page are public" "$(code "$U/static/icon-512.png") $(code "$U/static/apple-touch-icon.png") $(code "$U/static/offline.html")" "200 200 200"
expect "the offline worker, from / (JavaScript)" "$(curl -s -o /dev/null -w '%{http_code} %{content_type}' "$U/sw.js")" "200 text/javascript; charset=utf-8"
grep -q 'mode === "navigate"' "$HERE/dashboard/static/sw.js" && ! grep -q "/api/" "$HERE/dashboard/static/sw.js" && ok "the worker caches only the offline page, never the dashboard's data" || bad "sw.js caches more"
expect "login page renders"                      "$(code "$U/login")" 200
grep -q 'Test &lt;b&gt;Box&lt;/b&gt;' <<<"$(curl -s "$U/login")" && ok "title is HTML-escaped on login page" || bad "title not escaped"

expect "wrong password -> 401"                   "$(code -d 'username=boss&password=nope' "$U/login")" 401
expect "wrong user -> 401"                       "$(code -d 'username=root&password=correct+horse+battery' "$U/login")" 401

JAR="$T/jar"
expect "right password -> 303"                   "$(code -c "$JAR" -d 'username=boss&password=correct+horse+battery' "$U/login")" 303
grep -q 'HttpOnly' "$JAR" && ok "session cookie is HttpOnly" || bad "cookie not HttpOnly"
grep -qi 'samesite=strict' <<<"$(curl -s -i -d 'username=boss&password=correct+horse+battery' "$U/login")" && ok "session cookie is SameSite=Strict" || bad "cookie not SameSite"
# the wanted list through the dashboard: signed in, JSON only, only the four fields passed on
expect "wanted: signed out -> 401" "$(code -H 'Content-Type: application/json' -d '{"query":"Dune"}' "$U/api/wanted")" 401
expect "wanted: a form post -> 415 (what another site could send)" "$(code -b "$JAR" -d 'query=Dune' "$U/api/wanted")" 415
r="$(curl -s -b "$JAR" -H 'Content-Type: application/json' -d '{"query":"Dune","year":2021,"kind":"movie","evil":"x"}' "$U/api/wanted")"
jq -e '.wanted.query == "Dune" and .wanted.year == 2021 and (.wanted | has("evil") | not)' <<<"$r" >/dev/null && ok "wanted: passed on to medialib (only query/kind/year/artist)" || bad "wanted post: $r"
[[ "$(curl -s -b "$JAR" "$U/api/wanted" | jq 'length')" == 1 ]] && ok "wanted: the list through the dashboard" || bad "wanted list"
big="$(python3 -c 'print("Heat (1995)\n" * 9000, end="")')"
r="$(jq -n --arg t "$big" '{text: $t, status: "known", evil: 1}' | curl -s -b "$JAR" -H 'Content-Type: application/json' --data-binary @- "$U/api/import")"
jq -e --arg t "$big" '.wanted.text == $t and (.wanted.text | length) > 90000 and (.wanted | has("evil") | not)' <<<"$r" >/dev/null && ok "import: a long list passed on to medialib (text and status only)" || bad "import: $(head -c 200 <<<"$r")"
expect "import: signed out -> 401" "$(code -H 'Content-Type: application/json' -d '{"text":"Heat"}' "$U/api/import")" 401
p="$(curl -s -b "$JAR" "$U/api/franchise?q=MCU" | jq -r '.items[0].poster')"
[[ "$p" == "/api/poster?u=https%3A%2F%2Fimage.tmdb.org%2Ft%2Fp%2Fw185%2Fim.jpg" ]] && ok "catalog posters served through the dashboard (the page loads nothing from elsewhere)" || bad "poster rewrite: $p"
expect "poster: a host not on the list -> 404" "$(code -b "$JAR" "$U/api/poster?u=https%3A%2F%2Fevil.example%2Fx.jpg")" 404
expect "poster: plain http -> 404" "$(code -b "$JAR" "$U/api/poster?u=http%3A%2F%2Fimage.tmdb.org%2Fx.jpg")" 404
expect "catalog routes need a login" "$(code "$U/api/franchise?q=MCU")" 401
expect "only the catalog's own routes are passed on" "$(code -b "$JAR" -H 'Content-Type: application/json' -d '{}' "$U/api/titles/1/../../stats")" 404
expect "index loads with session"                "$(code -b "$JAR" "$U/")" 200
expect "app.js loads with session"               "$(code -b "$JAR" "$U/static/app.js")" 200
expect "path traversal blocked"                  "$(code -b "$JAR" --path-as-is "$U/static/../app.py")" 404
expect "encoded traversal blocked"               "$(code -b "$JAR" --path-as-is "$U/static/%2e%2e/app.py")" 404
grep -qi "content-security-policy: default-src 'self'" <<<"$(curl -s -i -b "$JAR" "$U/")" && ok "CSP header present" || bad "CSP missing"
grep -qi 'x-frame-options: DENY' <<<"$(curl -s -i -b "$JAR" "$U/")" && ok "clickjacking header present" || bad "X-Frame-Options missing"

sleep 3   # let the collector take a few samples
L="$(curl -s -b "$JAR" "$U/api/live")"
jq -e '.cpu.total >= 0 and (.cpu.cores|length) >= 1 and .mem.total > 0 and (.procs|length) > 0 and (.history.cpu|length) >= 1' <<<"$L" >/dev/null && ok "live stats: cpu, memory, processes, history" || { bad "live stats incomplete"; echo "$L" | head -c 400; }
# the slow collector probes every listening port: on a busy machine the first round takes a while
for _ in $(seq 1 120); do S="$(curl -s -b "$JAR" "$U/api/slow")"; jq -e '.info.hostname != null' <<<"$S" >/dev/null 2>&1 && break; sleep 0.5; done
jq -e '.info.hostname != null and (.disks|type)=="array" and (.services|type)=="array"' <<<"$S" >/dev/null && ok "slow stats: info, disks, services" || { bad "slow stats incomplete"; echo "$S" | head -c 400; }
jq -e '.gpu.model == "Intel Arrow Lake-S" and .gpu.method == "qsv" and (.gpu.encode | index("av1"))' <<<"$S" >/dev/null && ok "GPU from the gpu module" || bad "gpu: $(jq -c .gpu <<<"$S")"
jq -e '.network.links[0] == {"name":"lan","dev":"lo","state":"unknown","addr":""} and .network.links[1].state == "missing" and .network.exposed[0] == {"app":"jellyfin","port":"8096","links":["lan","wan"]}' <<<"$S" >/dev/null \
  && ok "connections: links with their state, where apps answer" || bad "network: $(jq -c .network <<<"$S")"
jq -e '.problems == ["disk /srv is 95% full (/dev/sdb1)"]' <<<"$S" >/dev/null && ok "health problems from sf-health (the digest marker is not one)" || bad "problems: $(jq -c .problems <<<"$S")"
jq -e '.library.total == 12 and .library.by_kind.episode == 10 and .library.hours == 9.5' <<<"$S" >/dev/null && ok "library numbers from medialib's API" || bad "library: $(jq -c .library <<<"$S")"
jq -e --argjson p "$PORT" '[.services[] | select(.port==$p and .web==true and .name=="Dashboard")] | length == 1' <<<"$S" >/dev/null && ok "own port detected as a web service" || bad "own port not listed"
jq -e '.docker == null' <<<"$S" >/dev/null && ok "missing docker socket handled gracefully" || bad "docker handling"
jq -e '.links[0].name=="Router" and .access.ssh_user=="boss" and .access.ssh_port==2222' <<<"$S" >/dev/null && ok "custom links + tunnel info passed to the UI" || bad "links/access info"

# a web server on another port must be discovered, with its <title>
FAKEPORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
python3 - "$T" "$FAKEPORT" <<'PY' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b=b"<html><head><title>Fake App</title></head></html>"; self.send_response(200); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self,*a): pass
http.server.ThreadingHTTPServer(("127.0.0.1",int(sys.argv[2])),H).serve_forever()
PY
FAKE=$!; sleep 0.5
for _ in $(seq 1 30); do
  S="$(curl -s -b "$JAR" "$U/api/slow")"
  jq -e --argjson fp "$FAKEPORT" '[.services[]|select(.port==$fp and .web==true and .title=="Fake App" and .scope=="loopback")]|length==1' <<<"$S" >/dev/null && break; sleep 1
done
jq -e --argjson fp "$FAKEPORT" '[.services[]|select(.port==$fp and .web==true and .title=="Fake App" and .scope=="loopback")]|length==1' <<<"$S" >/dev/null && ok "discovered a new web service and read its title" || bad "web service discovery"
kill $FAKE 2>/dev/null || true

a="$(curl -s -b "$JAR" "$U/api/audit")"
jq -e '.enabled and (.entries | map(.action) | index("signed in") != null) and (.entries | map(.action) | index("sign-in failed") != null)
       and (.entries[] | select(.action == "requested") | .detail) == "Dune movie 2021" and .entries[0].at >= .entries[-1].at' <<<"$a" >/dev/null \
  && ok "audit: sign-ins (and failed ones), the request with its title, newest first" || bad "audit: $a"
expect "audit: signed out -> 401" "$(code "$U/api/audit")" 401
echo "== behind the single sign-on (DASH_AUTH=sso)"
SSO=(-H 'X-Serverforge-SSO: sso-s3cret-xyz' -H 'Remote-User: alice')
[[ "$(curl -s "${SSO[@]}" "$U/api/me" | jq -r '.user + " " + (.sso|tostring)')" == "alice true" && "$(code "${SSO[@]}" "$U/api/live")" == 200 && "$(code "${SSO[@]}" "$U/login")" == 303 ]] \
  && ok "sso: Authelia's user, with the guarded site's secret: signed in, no second password" || bad "sso user: $(curl -s "${SSO[@]}" "$U/api/me")"
expect "sso: a wrong secret -> 401" "$(code -H 'X-Serverforge-SSO: nope' -H 'Remote-User: alice' "$U/api/live")" 401
expect "sso: Remote-User without the secret (the public site, a tunnel) -> 401" "$(code -H 'X-Serverforge-Proxy: whatever' -H 'Remote-User: admin' "$U/api/live")" 401
expect "sso: a name with odd characters -> 401" "$(code -H 'X-Serverforge-SSO: sso-s3cret-xyz' -H 'Remote-User: a b<' "$U/api/live")" 401
h="$(curl -s -D - -o /dev/null "${SSO[@]}" -X POST "$U/logout")"
grep -qi '^location: https://auth.home.lan/logout' <<<"$h" && grep -qi "form-action 'self' https://auth.home.lan" <<<"$h" && ok "sso: Sign out goes to the single sign-on's sign-out (and the page allows that)" || bad "sso logout: $h"
expect "logout works"                            "$(code -b "$JAR" -c "$JAR" -X POST "$U/logout")" 303
grep -q '"signed out"' "$T/audit.jsonl" && [[ "$(stat -c %a "$T/audit.jsonl")" == 600 ]] && ok "audit: the sign-out too; the file is 0600" || bad "audit file: $(stat -c %a "$T/audit.jsonl")"
expect "session is dead after logout"            "$(code -b "$JAR" "$U/api/live")" 401

expect "foreign Host header refused (DNS rebinding)"  "$(code -H 'Host: evil.example:8880' "$U/login")" 400
expect "localhost Host header accepted"             "$(code -H "Host: localhost:$PORT" "$U/login")" 200
expect "bad Content-Length refused"                 "$(code -X POST -H 'Content-Length: -5' "$U/login")" 413
code -c "$T/jar2" -d 'username=boss&password=correct+horse+battery' "$U/login" >/dev/null
before="$(grep -c '/api/live' "$T/log" || true)"
for _ in 1 2 3; do curl -s -o /dev/null -b "$T/jar2" "$U/api/live"; done
expect "routine polling is not logged" "$(grep -c '/api/live' "$T/log" || true)" "$before"

# brute force: 5 failures then locked out (even for the right password)
for _ in 1 2 3 4 5; do code -d 'username=boss&password=x' "$U/login" >/dev/null; done
expect "after 5 failures even the right password is refused (429)"             "$(code -d 'username=boss&password=correct+horse+battery' "$U/login")" 429
expect "a spoofed X-Forwarded-For does not get around the limit" "$(code -H 'X-Forwarded-For: 198.51.100.7' -d 'username=boss&password=correct+horse+battery' "$U/login")" 429
# parallel guesses are counted before they are checked: 8 at once must not all get through to the hash
pids=()
for _ in 1 2 3 4 5 6 7 8; do code -H 'X-Forwarded-For: 1.1.1.1' -d 'username=boss&password=x' "$U/login" >>"$T/par" & pids+=($!); done
wait "${pids[@]}"
[[ "$(grep -c 401 "$T/par" || true)" -eq 0 ]] && ok "parallel guesses all refused once locked" || bad "parallel guesses reached the password check"

echo "== behind a reverse proxy (trust_proxy): each real client has its own limit"
PORT2="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
jq --argjson p "$PORT2" '.port=$p | .trust_proxy=true | .proxy_secret="s3cret-from-caddy" | del(.docker_socket) | .docker_snapshot="'"$T"'/docker.json"' "$T/config.json" >"$T/config2.json"
python3 "$HERE/dashboard/app.py" --config "$T/config2.json" >"$T/log2" 2>&1 &
PID2=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT2/healthz" && break; sleep 0.1; done
U2="http://127.0.0.1:$PORT2"
PX=(-H 'X-Serverforge-Proxy: s3cret-from-caddy')
for _ in 1 2 3 4 5; do code "${PX[@]}" -H 'X-Forwarded-For: 203.0.113.50' -d 'username=boss&password=x' "$U2/login" >/dev/null; done
expect "the attacker (per X-Forwarded-For) is locked out"  "$(code "${PX[@]}" -H 'X-Forwarded-For: 203.0.113.50' -d 'username=boss&password=correct+horse+battery' "$U2/login")" 429
expect "another client still gets in"                     "$(code "${PX[@]}" -H 'X-Forwarded-For: 203.0.113.51' -d 'username=boss&password=correct+horse+battery' "$U2/login")" 303
grep -qi 'set-cookie:.*; Secure' <<<"$(curl -s -i "${PX[@]}" -H 'X-Forwarded-For: 203.0.113.52' -H 'X-Forwarded-Proto: https' -d 'username=boss&password=correct+horse+battery' "$U2/login")" \
  && ok "cookie is Secure behind HTTPS" || bad "cookie not Secure behind HTTPS"
# a local client (SSH tunnel, local user) without Caddy's secret cannot pick its own X-Forwarded-For
for i in 1 2 3 4 5; do code -H "X-Forwarded-For: 198.51.100.$i" -d 'username=boss&password=x' "$U2/login" >/dev/null; done
expect "without the proxy secret, X-Forwarded-For is ignored" "$(code -H 'X-Forwarded-For: 198.51.100.99' -d 'username=boss&password=correct+horse+battery' "$U2/login")" 429
expect "a wrong secret is ignored too" "$(code -H 'X-Serverforge-Proxy: guess' -H 'X-Forwarded-For: 198.51.100.98' -d 'username=boss&password=correct+horse+battery' "$U2/login")" 429
kill "$PID2" 2>/dev/null || true

echo "== Docker through the snapshot file (the web app never gets the socket)"
python3 - "$T/docker.sock" <<'PY' &
import http.server, json, os, socketserver, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps([{"Names": ["/jellyfin"], "Image": "jellyfin/jellyfin", "State": "running", "Status": "Up 2 hours",
                            "Ports": [{"IP": "127.0.0.1", "PrivatePort": 8096, "PublicPort": 8096, "Type": "tcp"}]}]).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
    def address_string(self): return "unix"
class S(socketserver.ThreadingMixIn, socketserver.UnixStreamServer): daemon_threads = True
S(sys.argv[1], H).serve_forever()
PY
DOCK=$!
for _ in $(seq 1 30); do [[ -S "$T/docker.sock" ]] && break; sleep 0.1; done
python3 "$HERE/dashboard/app.py" --docker-snapshot --socket "$T/docker.sock" --out "$T/docker.json" --interval 2 >"$T/log3" 2>&1 &
SNAP=$!
for _ in $(seq 1 30); do [[ -s "$T/docker.json" ]] && break; sleep 0.2; done
jq -e '.containers[0].name=="jellyfin" and .containers[0].ports[0].host==8096' "$T/docker.json" >/dev/null && ok "snapshot service writes the container list" || { bad "snapshot file"; cat "$T/log3"; }
kill "$SNAP" "$DOCK" 2>/dev/null || true
R="$(cd "$HERE/dashboard" && python3 -c 'import sys, app; print(app.docker_snapshot_read(sys.argv[1]) is not None)' "$T/docker.json")"
expect "dashboard reads a fresh snapshot" "$R" "True"
touch -d '10 minutes ago' "$T/docker.json"
R="$(cd "$HERE/dashboard" && python3 -c 'import sys, app; print(app.docker_snapshot_read(sys.argv[1]))' "$T/docker.json")"
expect "a stale snapshot counts as 'Docker unavailable'" "$R" "None"

# VPN tunnels: asked inside the container through Docker's exec API (a fake Docker socket here)
R="$(cd "$HERE/dashboard" && python3 - "$T/fake-docker.sock" <<'PY'
import json, os, socketserver, sys, threading
import app
sock = sys.argv[1]
calls = []
class H(socketserver.StreamRequestHandler):
    def handle(self):
        line = self.rfile.readline().decode(); method, path = line.split()[:2]; n = 0
        while True:
            h = self.rfile.readline().decode().strip()
            if not h: break
            if h.lower().startswith("content-length:"): n = int(h.split(":")[1])
        body = json.loads(self.rfile.read(n) or b"{}"); calls.append((method, path, body))
        if path.endswith("/exec"):
            out, code = json.dumps({"Id": "e1"}), "201 Created"
        else:
            out, code = '{"public_ip":"203.0.113.7","country":"Netherlands","city":"Amsterdam"}', "200 OK"
        self.wfile.write(("HTTP/1.1 %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % (code, len(out), out)).encode())
srv = socketserver.UnixStreamServer(sock, H); threading.Thread(target=srv.serve_forever, daemon=True).start()
cs = [{"name": "media-tunnel-proton-1", "state": "running", "status": "Up 2 hours (healthy)", "image": "", "ports": []},
      {"name": "media-tunnel-mullvad-1", "state": "exited", "status": "Exited (1) 5 minutes ago", "image": "", "ports": []},
      {"name": "media-sonarr-1", "state": "running", "status": "Up 2 hours", "image": "", "ports": []}]
t = app.tunnel_info(sock, cs)
cmd = calls[0][2]["Cmd"]
print(json.dumps(t, sort_keys=True), cmd[-1], len(calls))
PY
)"
expect "tunnels: up with where it comes out; a stopped one is DOWN; other containers ignored" "$R" \
  '[{"city": "Amsterdam", "country": "Netherlands", "name": "proton", "public_ip": "203.0.113.7", "status": "Up 2 hours (healthy)", "up": true}, {"name": "mullvad", "status": "Exited (1) 5 minutes ago", "up": false}] http://127.0.0.1:8000/v1/publicip/ip 2'
rm -rf "$HERE/dashboard/__pycache__"

if [[ $fail -eq 0 ]]; then echo "DASHBOARD TESTS PASSED"; else echo "DASHBOARD TESTS FAILED"; echo "--- server log"; tail -20 "$T/log"; exit 1; fi
