#!/usr/bin/env bash
# sf-gateway against fakes (setup.sh, medialib, Authelia): username + password + keyfile, nothing less;
# challenges used once; a refresh needs the device's signature; revoked devices and family roles; the
# media pass-through records who asked; server changes are plan -> approve -> run, refused when the
# config changed meanwhile; secrets never shown; the Authelia session handed to the app.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PY="${SF_TEST_PY:-python3}"
"$PY" -c "import cryptography" 2>/dev/null || { echo "SKIP: python3-cryptography missing (set SF_TEST_PY)"; exit 0; }
T="$(mktemp -d)"
trap 'kill "${GW:-0}" "${FK:-0}" "${SSHD:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
port() { "$PY" -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'; }
GP="$(port)" FP="$(port)" SP="$(port)"

# ---- fakes: setup.sh, medialib, Authelia
mkdir -p "$T/forge" "$T/etc"
cat >"$T/forge/setup.sh" <<'EOS'
#!/usr/bin/env bash
ALL_MODULES=(base user ssh media gateway backup)
echo "$*" >>"$(dirname "$0")/runs.log"
case "$*" in
  *--status*) echo '{"serverforge":"x","host":"box","health":{"ok":true,"problems":[]},"containers":[]}' ;;
  *" -n "*|*" -n") c="$(echo "$*" | sed 's/.*-c \([^ ]*\).*/\1/')"; grep -q '^BROKEN=' "$c" && { echo '{"ok":false,"error":"bad config"}'; exit 1; }
                   echo '{"ok":true,"dry_run":true,"plan":["media"],"modules":[{"name":"media","status":"ok","changes":["would write x"]}]}' ;;
  *" -y"*) echo '{"ok":true,"dry_run":false,"plan":["media"],"failed":[]}' ;;
esac
EOS
chmod +x "$T/forge/setup.sh"
CFG_MODE=640
printf 'MODULES="media,demo"\nJELLYFIN_BIND="127.0.0.1"\nNOTIFY_NTFY_TOKEN="tk_secret123"\n' >"$T/config.env"; chmod "$CFG_MODE" "$T/config.env"
printf 'admin_PASSWORD=ssopw-admin\n' >"$T/etc/sso.env"
printf 'JF_USER=jfadmin\nJF_PASS=jfpw\nND_USER=ndadmin\nND_PASS=ndpw\nABS_USER=root\nABS_PASS=abspw\n' >"$T/etc/credentials.env"
printf -- '-----BEGIN CERTIFICATE-----\nMIIBfake\n-----END CERTIFICATE-----\n' >"$T/etc/root.crt"
cat >"$T/fake-sfp" <<EOS
#!/bin/sh
{ printf '%s|' "\$@"; printf ' stdin=%s\n' "\$(cat)"; } >>"$T/sfp.log"
case "\$1" in
  services) echo '[{"service":"jellyfin","available":true}]' ;;
  install) case "\$3" in Bad*) echo '{"error":"not in the catalog"}'; exit 1 ;; esac; echo '{"installed":"x"}' ;;
  *) echo '{"ok":true}' ;;
esac
EOS
chmod +x "$T/fake-sfp"
cat >"$T/fake-docker" <<EOS
#!/bin/sh
echo "\$*" >>"$T/docker.log"
case "\$1" in
  ps) printf 'media-jellyfin-1\nsso-authelia-1\nmine-app-1\nmedia-sonarr-1\nx-lost-1\n' ;;
  inspect) n="\$(eval echo "\\\$\$#")"; case "\$3" in
      *compose.project*) case "\$n" in
          media-jellyfin-1) p=media s=jellyfin f=media.yml i=sha256:old ;; media-sonarr-1) p=media s=sonarr f=media.yml i=sha256:new ;;
          sso-authelia-1) p=sso s=authelia f=sso.yml i=sha256:old ;; x-lost-1) p=media s=lost f=media.yml i=sha256:old ;; *) p=mine s=app f=mine.yml i=sha256:old ;; esac
        printf '%s\t%s\t%s\t%s\t%s\n' "\$i" "img/\$s:latest" "\$p" "\$s" "$T/compose/\$f" ;;
      *) [ -e "$T/broken-\$n" ] && echo "exited 0" || echo "running 0 healthy" ;; esac ;;
  image) case "\$5" in serverforge-rollback/media-jellyfin-1*) echo sha256:old ;; serverforge-rollback/*) echo sha256:gone ;; *) echo sha256:new ;; esac ;;
  tag) case "\$2 \$3" in "sha256:old serverforge-rollback/media-jellyfin-1"*|"sha256:old serverforge-rollback/x-lost"*) exit 1 ;; esac; case "\$2" in serverforge-rollback/*) touch "$T/tagged" ;; esac ;;
  compose) for a; do last="\$a"; done; [ "\$last" = authelia ] && { [ -e "$T/tagged" ] && rm -f "$T/broken-sso-authelia-1" || touch "$T/broken-sso-authelia-1"; }; true ;;
  logs) for i in 1 2 3 4 5; do echo "2026-12-25T10:0\$i out line \$i"; done; echo "2026-12-25T10:06 err line" >&2 ;;
  restart) [ "\$4" = "sso-authelia-1" ] && { echo "Error: cannot restart" >&2; exit 1; }; echo "\$4" ;;
esac
EOS
chmod +x "$T/fake-docker"
cat >"$T/fake.py" <<'EOS'
import json, sys, http.server
log = open(sys.argv[2], "a")
JF = {"Hand": "x"}      # Jellyfin users and their passwords ("Hand" was made by hand)
ND = {"ndadmin": "ndpw", "hand": "y"}   # Navidrome users
AB = {"root": "abspw", "hand": "z"}     # Audiobookshelf users
class H(http.server.BaseHTTPRequestHandler):
    def out(self, code, obj, hdr=None):
        b = json.dumps(obj).encode(); self.send_response(code)
        for k, v in (hdr or {}).items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        log.write("GET " + self.path + "\n"); log.flush()
        if self.path == "/nd/api/user":
            if self.headers.get("x-nd-authorization") != "Bearer ndtok-ndadmin": return self.out(401, {})
            return self.out(200, [{"userName": n} for n in ND])
        if self.path == "/abs/api/users":
            if self.headers.get("Authorization") != "Bearer abs-root": return self.out(401, {})
            return self.out(200, {"users": [{"username": n} for n in AB]})
        if self.path == "/jf/Users":
            if 'Token="jftok"' not in (self.headers.get("Authorization") or ""): return self.out(401, {})
            return self.out(200, [{"Name": n} for n in ["jfadmin", *JF]])
        self.out(200, [{"title": "Dune", "status": "have"}])
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        log.write("POST " + self.path + " " + body + "\n"); log.flush()
        if self.path == "/jf/Users/AuthenticateByName":
            d = json.loads(body)
            if d == {"Username": "jfadmin", "Pw": "jfpw"} and 'DeviceId="sfgw-' in (self.headers.get("Authorization") or ""):
                return self.out(200, {"AccessToken": "jftok", "ServerId": "srv1", "User": {"Id": "u1", "ServerName": "box"}})
            if JF.get(d.get("Username")) == d.get("Pw") and d.get("Username") != "Hand":
                return self.out(200, {"AccessToken": "tok-" + d["Username"], "ServerId": "srv1", "User": {"Id": "id-" + d["Username"]}})
            return self.out(401, {})
        if self.path == "/abs/login":
            d = json.loads(body); u = d.get("username")
            if AB.get(u) != d.get("password") or u == "hand": return self.out(401, {})
            if self.headers.get("x-return-tokens") == "true": return self.out(200, {"user": {"accessToken": "abs-" + u}})
            self.send_response(200)
            for v in (f"refresh_token=rt-{u}; Path=/; HttpOnly", f"connect.sid=s%3A{u}; Path=/; HttpOnly"): self.send_header("Set-Cookie", v)
            self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}"); return
        if self.path == "/abs/api/users":
            if self.headers.get("Authorization") != "Bearer abs-root": return self.out(401, {})
            d = json.loads(body); AB[d["username"]] = d["password"]
            return self.out(200, {"user": {"id": "id-" + d["username"], "type": d["type"]}})
        if self.path == "/nd/auth/login":
            d = json.loads(body)
            if ND.get(d.get("username")) == d.get("password") and d.get("username") != "hand":
                u = d["username"]
                return self.out(200, {"id": "id-" + u, "username": u, "isAdmin": u == "ndadmin", "token": "ndtok-" + u, "subsonicSalt": "s", "subsonicToken": "t", "lastFMApiKey": "no"})
            return self.out(401, {})
        if self.path == "/nd/api/user":
            if self.headers.get("x-nd-authorization") != "Bearer ndtok-ndadmin": return self.out(401, {})
            d = json.loads(body); ND[d["userName"]] = d["password"]
            return self.out(200 if not d.get("isAdmin") else 400, {"id": "id-" + d["userName"]})
        if self.path == "/seerr/api/v1/auth/jellyfin":
            d = json.loads(body)
            if (d.get("username"), d.get("password")) == ("jfadmin", "jfpw") or (d.get("username") in JF and JF[d["username"]] == d.get("password") and d["username"] != "Hand"):
                return self.out(200, {"id": 1}, {"Set-Cookie": f"connect.sid=s%3A{d['username']}.sig; Path=/; HttpOnly"})
            return self.out(401, {})
        if self.path == "/jf/Users/New":
            if 'Token="jftok"' not in (self.headers.get("Authorization") or ""): return self.out(401, {})
            d = json.loads(body); JF[d["Name"]] = d["Password"]
            return self.out(200, {"Name": d["Name"], "Id": "id-" + d["Name"]})
        if self.path == "/sso/api/firstfactor":
            d = json.loads(body)
            if d.get("password") == "ssopw-admin": return self.out(200, {"status": "OK"}, {"Set-Cookie": "authelia_session=sess123; Path=/; HttpOnly"})
            return self.out(401, {"status": "KO"})
        self.out(201, {"wanted": {"id": 1}})
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOS
"$PY" "$T/fake.py" "$FP" "$T/fake.log" & FK=$!
cat >"$T/gw.json" <<EOS
{"port": $GP, "db": "$T/gw.db", "server_url": "https://gateway.home.lan", "server_name": "box", "ca_sha256": "ab12", "ca_file": "$T/etc/root.crt",
 "forge_dir": "$T/forge", "config_path": "$T/config.env", "medialib_url": "http://127.0.0.1:$FP",
 "plugins_cmd": "$T/fake-sfp", "docker_cmd": "$T/fake-docker", "update_settle": 0, "app_update_cmd": "$HERE/docker/sf-app-update", "sso_passwords": "$T/etc/sso.env", "jellyfin_url": "http://127.0.0.1:$FP/jf", "seerr_url": "http://127.0.0.1:$FP/seerr", "navidrome_url": "http://127.0.0.1:$FP/nd", "audiobookshelf_url": "http://127.0.0.1:$FP/abs", "sso_url": "http://127.0.0.1:$FP/sso", "media_etc": "$T/etc",
 "ssh_port": $SP, "ssh_user": "admin", "ssh_keys_file": "$T/home/.ssh/authorized_keys", "ssh_etc": "$T/sshetc", "addon_dirs": ["$T/shipped", "$T/own"], "addon_backups": "$T/addon-backups", "nas_root": "$T/nas", "nas_shares": ["public", "gone"], "proc": "$T/proc", "history_disk": "$T", "git_cmd": "$T/fake-git", "backup_state": "$T/bstate", "restic_env": "$T/restic.env", "systemctl_cmd": "$T/fake-systemctl", "restic_env_local": "$T/restic.env.local", "gpu_json": "$T/gpu.json", "gpu_load": "$T/gpuload.json", "backup_ssh_dir": "$T/rootssh", "ssh_keyscan": "$T/fake-keyscan", "sftp_cmd": "$T/fake-sftp",
 "services": [{"name": "Radarr", "url": "https://radarr.home.lan", "auth": "authelia"}, {"name": "Jellyfin", "url": "https://jellyfin.home.lan", "family": true}]}
EOS
export SF_GATEWAY_CONFIG="$T/gw.json"
gw() { "$PY" "$HERE/gateway/sf-gateway" "$@"; }

echo "== users and keyfiles"
printf 'correct horse battery\n' | gw user add admin >/dev/null
printf 'family password 1\n' | gw user add maria --role family >/dev/null
(cd "$T" && gw device add admin phone --no-qr >/dev/null && gw device add admin laptop --no-qr >/dev/null && gw device add maria tablet --no-qr >/dev/null)
K="$T/admin-phone.sfkey"
[[ "$(stat -c %a "$K")" == 600 ]] && jq -e '.server_url == "https://gateway.home.lan" and .ca_sha256 == "ab12" and .user == "admin" and .device == "phone" and (.private_key | length) == 43' "$K" >/dev/null \
  && ok "keyfile: root-only, carries the server's address and certificate fingerprint, the device's private key" || bad "keyfile: $(cat "$K")"
! grep -q "$(jq -r .private_key "$K")" < <(sqlite3 "$T/gw.db" "SELECT * FROM devices" 2>/dev/null) && ok "the server keeps only the public key" || bad "private key stored"
set +e; printf 'short\n' | gw user add bob >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "passwords under 10 characters refused" || bad "short password"

# a tiny client: challenge, sign, login / refresh
cat >"$T/client.py" <<'EOS'
import base64, json, os, sys, urllib.request, urllib.error
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
B = sys.argv[1]
def b64(b): return base64.urlsafe_b64encode(b).decode().rstrip("=")
def unb64(s): return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
def call(path, body=None, token=None, method=None, ctype="application/json"):
    h = {"Content-Type": ctype}
    if os.environ.get("XFF"): h["X-Forwarded-For"] = os.environ["XFF"]   # another client, as Caddy reports it
    if token: h["Authorization"] = "Bearer " + token
    req = urllib.request.Request(B + path, data=json.dumps(body).encode() if body is not None else None, headers=h, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as r: return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read() or b"null")
def sign(kf, ch, sid, user=None, dev=None):
    k = Ed25519PrivateKey.from_private_bytes(unb64(kf["private_key"]))
    msg = f"serverforge-login\n{sid}\n{user or kf['user']}\n{dev or kf['device_id']}\n{ch}".encode()
    return b64(k.sign(msg))
cmd = sys.argv[2]
if cmd in ("login", "refresh"):
    kf = json.load(open(sys.argv[3])); pw = sys.argv[4]; user = sys.argv[5] if len(sys.argv) > 5 and sys.argv[5] else kf["user"]
    signer = json.load(open(sys.argv[6])) if len(sys.argv) > 6 and sys.argv[6] else kf
    cc, c = call("/api/v1/auth/challenge", {"user": user, "device_id": kf["device_id"]})
    if cc != 200:
        print(json.dumps({"code": cc, **(c or {})})); sys.exit(0)
    body = {"user": user, "device_id": kf["device_id"], "challenge": c["challenge"], "signature": sign(signer, c["challenge"], c["server_id"], user, kf["device_id"])}
    if cmd == "login": body["password"] = pw
    else: body["refresh"] = pw
    code, d = call("/api/v1/auth/" + cmd, body)
    if len(sys.argv) > 7 and sys.argv[7] == "replay":
        code, d = call("/api/v1/auth/" + cmd, body)
    print(json.dumps({"code": code, **(d or {})}))
else:
    method = sys.argv[2]; path = sys.argv[3]; tok = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] else None
    body = json.loads(sys.argv[5]) if len(sys.argv) > 5 and sys.argv[5] else (None if method == "GET" else {})
    ctype = sys.argv[6] if len(sys.argv) > 6 else "application/json"
    code, d = call(path, body, tok, method, ctype)
    print(json.dumps({"code": code, "body": d}))
EOS
"$PY" "$HERE/gateway/sf-gateway" serve >"$T/gw.log" 2>&1 & GW=$!   # not through gw(): $! must be the server itself
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$GP/api/v1/hello" >/dev/null 2>&1 && break; sleep 0.1; done
B="http://127.0.0.1:$GP"
cl() { "$PY" "$T/client.py" "$B" "$@"; }
[[ "$(curl -fs "$B/api/v1/ca" | jq -r '.sha256 + " " + (.pem | startswith("-----BEGIN CERTIFICATE") | tostring)')" == "ab12 true" ]] && ok "/ca: the root to pin, with its fingerprint, before sign-in" || bad "/ca"

echo "== login: all three, or nothing"
r="$(cl login "$K" 'correct horse battery')"
jq -e '.code == 200 and .role == "admin" and (.access | length) > 30 and (.refresh | length) > 30 and .device == "phone"' <<<"$r" >/dev/null && ok "username + password + keyfile: signed in" || bad "login: $r"
A="$(jq -r .access <<<"$r")" R="$(jq -r .refresh <<<"$r")"
[[ "$(cl login "$K" 'wrong password' | jq .code)" == 401 ]] && ok "wrong password: refused" || bad "wrong password accepted"
[[ "$(cl login "$K" 'correct horse battery' "" "$T/admin-laptop.sfkey" | jq .code)" == 401 ]] && ok "signed with another device's key: refused" || bad "wrong key accepted"
[[ "$(cl login "$T/maria-tablet.sfkey" 'correct horse battery' admin | jq .code)" == 401 ]] && ok "someone else's device for this user: refused" || bad "other user's device accepted"
[[ "$(cl login "$K" 'correct horse battery' "" "" replay | jq .code)" == 401 ]] && ok "a challenge works once (no replay)" || bad "replayed challenge"
[[ "$(cl GET /api/v1/me "$A" | jq -r '.body.user + " " + .body.device')" == "admin phone" ]] && ok "the token works" || bad "token"

echo "== refresh: the token AND the device's signature"
r2="$(cl refresh "$K" "$R")"; [[ "$(jq .code <<<"$r2")" == 200 ]] && ok "refresh with a fresh signature" || bad "refresh: $r2"
[[ "$(cl refresh "$K" "$R" | jq .code)" == 401 ]] && ok "a refresh token works once" || bad "refresh token reused"
R2="$(jq -r .refresh <<<"$r2")"
[[ "$(cl refresh "$K" "$R2" "" "$T/admin-laptop.sfkey" | jq .code)" == 401 ]] && ok "a stolen refresh token without the device's key: useless" || bad "refresh without key"
A="$(cl login "$K" 'correct horse battery' | jq -r .access)"

echo "== roles"
F="$(cl login "$T/maria-tablet.sfkey" 'family password 1' | jq -r .access)"
[[ "$(cl GET /api/v1/status "$F" | jq .code)" == 403 && "$(cl POST /api/v1/plan "$F" '{"set":{"X":"1"}}' | jq .code)" == 403 ]] && ok "family: no server status, no server changes" || bad "family can admin"
[[ "$(cl GET /api/v1/media/titles "$F" | jq .code)" == 200 ]] && ok "family: the media catalog" || bad "family media"
[[ "$(cl GET /api/v1/services "$F" | jq -r '[.body[].name] | join(",")')" == "Jellyfin" ]] && ok "family: only the apps meant for them" || bad "family services"
[[ "$(cl GET /api/v1/status "$A" | jq -r '.body.host')" == box ]] && ok "admin: status" || bad "admin status"
[[ "$(cl GET /api/v1/status "$A" | jq '.body | has("gpu")')" == false ]] && ok "no GPU set up: none in the status" || bad "gpu without one"
echo '{"vendor":"intel","model":"Intel UHD 770","method":"qsv","encode":["h264","hevc"],"device":"/dev/dri/renderD128"}' >"$T/gpu.json"
printf '{"time":%s,"busy":42.5,"engines":{"render":3,"video":42.5},"temp_c":55}' "$(date +%s)" >"$T/gpuload.json"
[[ "$(cl GET /api/v1/status "$A" | jq -c '.body.gpu | [.model, .method, .busy, .video, .temp_c, has("device")]')" == '["Intel UHD 770","qsv",42.5,42.5,55,false]' ]] \
  && ok "the GPU in the status: model, how, and how busy it is now" || bad "gpu: $(cl GET /api/v1/status "$A" | jq -c .body.gpu)"
printf '{"time":1000,"busy":42.5}' >"$T/gpuload.json"
[[ "$(cl GET /api/v1/status "$A" | jq -c '.body.gpu | has("busy")')" == false ]] && ok "an old load sample: left out" || bad "old gpu load"
rm -f "$T/gpu.json" "$T/gpuload.json"

echo "== media through the gateway"
cl POST /api/v1/media/titles "$F" '{"query":"tmdb:438631","kind":"movie","evil":"x"}' >/dev/null
grep -q 'POST /api/titles {"query": "tmdb:438631", "kind": "movie", "by": "maria"}' "$T/fake.log" && ok "a request records who asked (maria); unknown fields dropped" || bad "media post: $(tail -2 "$T/fake.log")"

echo "== sessions for the web apps"
r="$(cl POST /api/v1/sessions/authelia "$A")"
jq -e '.code == 200 and .body.cookie.name == "authelia_session" and .body.cookie.value == "sess123"' <<<"$r" >/dev/null && ok "the single sign-on session handed to the app" || bad "authelia: $r"
r="$(cl POST /api/v1/sessions/jellyfin "$A")"
[[ "$(jq -r '.body | "\(.token) \(.user_id) \(.server_id)"' <<<"$r")" == "jftok u1 srv1" ]] && ok "Jellyfin: a token, the user and the server id (the app opens it signed in)" || bad "jellyfin session: $r"
r="$(cl POST /api/v1/sessions/jellyfin "$F")"
[[ "$(jq -r '.body | "\(.token) \(.user_id)"' <<<"$r")" == "tok-maria id-maria" ]] && ok "Jellyfin for a family account: a user of her own, made on first use" || bad "jellyfin for maria: $r"
[[ "$(stat -c %a "$T/jellyfin-users.json")" == 600 ]] && [[ "$(jq -r '.maria | length' "$T/jellyfin-users.json")" -ge 20 ]] && ! grep -q "$(jq -r .maria "$T/jellyfin-users.json")" "$T/gw.log" \
  && ok "its password: generated, root-only, never logged" || bad "jellyfin users file"
n="$(grep -c 'POST /jf/Users/New' "$T/fake.log")"; cl POST /api/v1/sessions/jellyfin "$F" >/dev/null
[[ "$(grep -c 'POST /jf/Users/New' "$T/fake.log")" == "$n" ]] && ok "the next time: the same user, nothing made" || bad "jellyfin user made twice"
[[ "$(cl POST /api/v1/sessions/seerr "$A" | jq -r '.body.cookie | "\(.name)=\(.value)"')" == "connect.sid=s%3Ajfadmin.sig" && "$(cl POST /api/v1/sessions/seerr "$F" | jq -r .body.cookie.value)" == "s%3Amaria.sig" ]] \
  && ok "Jellyseerr: a session with the same Jellyfin account (admin: the server's; family: their own)" || bad "seerr session: $(cl POST /api/v1/sessions/seerr "$F")"
[[ "$(cl POST /api/v1/sessions/navidrome "$A" | jq -r '.body.auth | "\(.username) \(.token) \(has("lastFMApiKey"))"')" == "ndadmin ndtok-ndadmin false" ]] \
  && [[ "$(cl POST /api/v1/sessions/navidrome "$F" | jq -r '.body.auth | "\(.username) \(.isAdmin)"')" == "maria false" ]] && [[ "$(stat -c %a "$T/navidrome-users.json")" == 600 ]] \
  && ok "Navidrome: the admin's sign-in; a family account gets a user of her own (root-only password); only what the web client needs" || bad "navidrome session: $(cl POST /api/v1/sessions/navidrome "$F")"
[[ "$(cl POST /api/v1/sessions/audiobookshelf "$A" | jq -r '[.body.cookies[] | "\(.name)=\(.value)"] | join(" ")')" == "refresh_token=rt-root connect.sid=s%3Aroot" ]] \
  && [[ "$(cl POST /api/v1/sessions/audiobookshelf "$F" | jq -r '.body.cookies[0].value')" == "rt-maria" ]] && [[ "$(stat -c %a "$T/audiobookshelf-users.json")" == 600 ]] \
  && ok "Audiobookshelf: its session cookies (root for admins, a user of her own for family accounts)" || bad "audiobookshelf session: $(cl POST /api/v1/sessions/audiobookshelf "$F")"
printf 'family password 2\n' | gw user add hand --role family >/dev/null; (cd "$T" && gw device add hand phone --no-qr >/dev/null)
H="$(cl login "$T/hand-phone.sfkey" 'family password 2' | jq -r .access)"
[[ "$(cl POST /api/v1/sessions/jellyfin "$H" | jq -r '"\(.code) \(.body.error)"')" == "409 Jellyfin already has a user called hand, made outside serverforge: sign in to Jellyfin itself" ]] \
  && ok "a Jellyfin user made by hand with that name is never taken over" || bad "hand-made user"
[[ "$(cl POST /api/v1/sessions/navidrome "$H" | jq .code)" == 409 && "$(cl POST /api/v1/sessions/audiobookshelf "$H" | jq .code)" == 409 ]] && ok "the same for Navidrome and Audiobookshelf" || bad "hand-made navidrome/abs user"
[[ "$(cl POST /api/v1/sessions/authelia "$F" | jq .code)" == 404 ]] && ok "no single sign-on account (maria): says so" || bad "authelia for maria"

echo "== server changes: plan, approve, run"
s="$(cl GET /api/v1/config "$A")"
jq -e '.body.settings | map(select(.key == "NOTIFY_NTFY_TOKEN"))[0].value == "•••"' <<<"$s" >/dev/null && ! grep -q tk_secret123 <<<"$s" && ok "config shown with secrets hidden" || bad "config: $s"
p="$(cl POST /api/v1/plan "$A" '{"set":{"JELLYFIN_BIND":"lan"}}')"
TOK="$(jq -r .body.approval_token <<<"$p")"
jq -e '.code == 200 and .body.plan.dry_run and (.body.changed_settings == ["JELLYFIN_BIND"])' <<<"$p" >/dev/null && grep -q '^JELLYFIN_BIND="127.0.0.1"' "$T/config.env" && ok "plan: a dry run, nothing changed yet" || bad "plan: $p"
j="$(cl POST /api/v1/apply "$A" "{\"approval_token\":\"$TOK\"}")"; JID="$(jq -r .body.job <<<"$j")"
for _ in $(seq 1 50); do st="$(cl GET "/api/v1/jobs/$JID" "$A" | jq -r .body.status)"; [[ "$st" != running ]] && break; sleep 0.1; done
[[ "$st" == "done" ]] && [[ "$(stat -c %a "$T/config.env")" == "$CFG_MODE" ]] && grep -q '^JELLYFIN_BIND=lan' "$T/config.env" && grep -q 'tk_secret123' "$T/config.env" && compgen -G "$T/config.env.before-*" >/dev/null \
  && ok "approved: the config changed (secrets kept, its mode kept, old one backed up) and the run went through" || bad "apply: $st $(cat "$T/config.env")"
[[ "$(cl POST /api/v1/apply "$A" "{\"approval_token\":\"$TOK\"}" | jq .code)" == 409 ]] && ok "an approval works once" || bad "approval reused"
TOK2="$(cl POST /api/v1/plan "$A" '{"set":{"JELLYFIN_BIND":"127.0.0.1"}}' | jq -r .body.approval_token)"
echo "# edited by hand" >>"$T/config.env"
[[ "$(cl POST /api/v1/apply "$A" "{\"approval_token\":\"$TOK2\"}" | jq .code)" == 409 ]] && ok "the config changed after the plan: refused" || bad "stale plan applied"
[[ "$(cl POST /api/v1/plan "$A" '{"set":{"BROKEN":"x"}}' | jq .code)" == 409 ]] && ok "a failing dry run: no approval token" || bad "broken plan approved"
TOK3="$(cl POST /api/v1/plan "$A" '{"set":{"JELLYFIN_BIND":"lan"},"modules":["media"]}' | jq -r .body.approval_token)"
j="$(cl POST /api/v1/apply "$A" "{\"approval_token\":\"$TOK3\"}")"; JID="$(jq -r .body.job <<<"$j")"
for _ in $(seq 1 50); do st="$(cl GET "/api/v1/jobs/$JID" "$A" | jq -r .body.status)"; [[ "$st" != running ]] && break; sleep 0.1; done
[[ "$st" == "done" ]] && grep -q -- "-y -m media --json$" < <(tail -1 "$T/forge/runs.log") && ok "a plan for some modules applies exactly those (not the whole config)" || bad "apply ran: $(tail -1 "$T/forge/runs.log")"
[[ "$(cl POST /api/v1/plan "$A" '{"set":{"BAD KEY":"x"}}' | jq .code)" == 400 ]] && ok "bad setting names refused" || bad "bad key"

cl POST /api/v1/media/import "$F" '{"text":"Heat (1995)\nArrival (2016)","status":"wanted","evil":1}' >/dev/null
grep -qF 'POST /api/import {"text": "Heat (1995)\nArrival (2016)", "status": "wanted", "by": "maria"}' "$T/fake.log" && ok "media import: the list and who asked, nothing else" || bad "media import: $(grep import "$T/fake.log")"
echo "== plugins"
[[ "$(cl GET /api/v1/plugins "$A" | jq -r '.body[0].service')" == jellyfin && "$(cl GET /api/v1/plugins "$F" | jq .code)" == 403 ]] && ok "plugins: admins only" || bad "plugins services"
cl POST /api/v1/plugins/jellyfin/install "$A" '{"id":"Fanart","version":"15.0.0.0"}' >/dev/null
grep -qF "install|jellyfin|Fanart|--version|15.0.0.0|--record|--config|$T/config.env|" "$T/sfp.log" && ok "install: recorded for every run, with the server's config" || bad "plugins install args: $(tail -1 "$T/sfp.log")"
cl POST /api/v1/plugins/navidrome/config "$A" '{"id":"lyrics","settings":{"config":{"a":1}}}' >/dev/null
grep -qF 'config|navidrome|lyrics|--set|--record|' "$T/sfp.log" && grep -qF 'stdin={"config": {"a": 1}}' "$T/sfp.log" && ok "settings travel on stdin, never on the command line" || bad "plugins config: $(tail -1 "$T/sfp.log")"
[[ "$(cl POST /api/v1/plugins/jellyfin/install "$A" '{"id":"-rf"}' | jq .code)" == 400 && "$(cl POST /api/v1/plugins/navidrome/install "$A" '{"source":"https://x/a.ndp","sha256":"nothex"}' | jq .code)" == 400 ]] \
  && ok "ids that look like options, and bad SHA-256s, refused" || bad "plugins validation"
r="$(cl POST /api/v1/plugins/jellyfin/install "$A" '{"id":"Bad one"}')"
[[ "$(jq -r '"\(.code) \(.body.error)"' <<<"$r")" == "409 not in the catalog" ]] && ok "sf-plugins' error comes back as it is" || bad "plugins error: $r"
grep -q 'plugins install jellyfin.*Bad one failed' < <(gw audit 20) && ok "audit: plugin changes, failures marked" || bad "plugins audit"

cl POST /api/v1/plugins/jellyfin/theme "$A" '{"id":"forge"}' >/dev/null
grep -qF "theme|jellyfin|forge|--record|" "$T/sfp.log" && grep -q 'jellyfin theme  *forge' < <(gw audit 30) && ok "jellyfin theme: applied and kept for every run, audited" || bad "theme: $(tail -1 "$T/sfp.log")"
cl POST /api/v1/plugins/jellyfin/theme "$A" '{"id":"https://x.example/t.css","check":true}' >/dev/null
grep -qF "theme|jellyfin|https://x.example/t.css|--check|" "$T/sfp.log" && ok "a theme from an address: checked first (its SHA-256, what it loads)" || bad "theme check: $(tail -1 "$T/sfp.log")"
t1="$(cl POST /api/v1/plugins/jellyfin/theme "$A" '{"id":"--record"}' | jq .code)" t2="$(cl POST /api/v1/plugins/jellyfin/theme "$A" '{"id":"http://x/t.css"}' | jq .code)" t3="$(cl POST /api/v1/plugins/jellyfin/theme "$F" '{"id":"forge"}' | jq .code)"
[[ "$t1 $t2 $t3" == "400 400 403" ]] && ok "theme: only ids, none or https; admins only" || bad "theme refusals: $t1 $t2 $t3"

echo "== containers"
r="$(cl GET '/api/v1/containers/media-jellyfin-1/logs?lines=3' "$A")"
[[ "$(jq -r '.body.lines | length' <<<"$r")" == 3 ]] && grep -q 'logs --tail 3 --timestamps media-jellyfin-1' "$T/docker.log" && ok "container logs: the last lines asked for" || bad "container logs: $r"
[[ "$(cl GET '/api/v1/containers/media-jellyfin-1/logs' "$F" | jq .code)" == 403 ]] && ok "containers: admins only" || bad "containers for family"
[[ "$(cl GET '/api/v1/containers/nope/logs' "$A" | jq .code)" == 404 && "$(cl POST '/api/v1/containers/-rm/restart' "$A" | jq .code)" == 404 ]] && ok "only containers that exist; no option-looking names" || bad "container names"
[[ "$(cl POST '/api/v1/containers/media-jellyfin-1/restart' "$A" | jq -r .body.restarted)" == media-jellyfin-1 && "$(cl POST '/api/v1/containers/sso-authelia-1/restart' "$A" | jq .code)" == 502 ]] \
  && grep -q 'container restart  *media-jellyfin-1' < <(gw audit 30) && grep -q 'sso-authelia-1 failed' < <(gw audit 30) && ok "container restart: done or its error, audited" || bad "container restart"

upd() {   # start the update, then ask how it is going until it is done (as the app does): its result as {code, body}
  local st; st="$(cl POST "/api/v1/containers/$1/update" "$A" | jq .code)"; [[ "$st" == 202 ]] || { echo "{\"code\": $st}"; return; }
  for _ in $(seq 1 50); do r="$(cl GET "/api/v1/containers/$1/update" "$A")"; [[ "$(jq .body.running <<<"$r")" == false ]] && break; sleep 0.2; done
  jq '{code: .body.code, body: .body}' <<<"$r"
}
mkdir -p "$T/compose"; printf '# managed by serverforge\n' >"$T/compose/media.yml"; cp "$T/compose/media.yml" "$T/compose/sso.yml"; echo 'services: {}' >"$T/compose/mine.yml"
r="$(upd media-jellyfin-1)"
[[ "$(jq -r .body.updated <<<"$r")" == media-jellyfin-1 ]] && grep -q "compose -p media -f $T/compose/media.yml up -d --no-deps jellyfin" "$T/docker.log" \
  && grep -qx 'image inspect -f {{.Id}} serverforge-rollback/media-jellyfin-1:previous' "$T/docker.log" && grep -qx 'rmi serverforge-rollback/media-jellyfin-1:previous' "$T/docker.log" && grep -q 'container update  *media-jellyfin-1: img/jellyfin:latest' < <(gw audit 30) \
  && ok "container update: the old image (kept by the weekly check) to go back to, recreated on the new one with its compose project, audited" || bad "container update: $r"
r="$(upd sso-authelia-1)"
[[ "$(jq .code <<<"$r")" == 409 && "$(jq .body.rolled_back <<<"$r")" == true ]] && grep -qx 'tag serverforge-rollback/sso-authelia-1:previous img/authelia:latest' "$T/docker.log" && [[ ! -e "$T/broken-sso-authelia-1" ]] && grep -q 'failed, rolled back' < <(gw audit 30) \
  && ok "container update: did not come up, so the old image is back (and said)" || bad "container rollback: $r"
[[ "$(upd mine-app-1 | jq -r .body.error)" == *"by hand"* && "$(upd media-sonarr-1 | jq -r .body.error)" == *newest* ]] \
  && ok "container update: not your own compose apps, not when there is nothing newer" || bad "container update refusals"
r="$(upd x-lost-1)"
[[ "$(jq .code <<<"$r")" == 500 && "$(jq -r .body.error <<<"$r")" == *"cannot be found"* ]] && ! grep -q 'no-deps lost' "$T/docker.log" \
  && ok "container update: refused when the old image is gone (nothing to go back to)" || bad "update without a way back: $r"
[[ "$(cl POST '/api/v1/containers/media-jellyfin-1/update' "$F" | jq .code)" == 403 && "$(cl GET '/api/v1/containers/media-jellyfin-1/update' "$F" | jq .code)" == 403 ]] && ok "container update: admins only" || bad "container update for family"

echo "== your own password"
(cd "$T" && gw device add maria phone2 --no-qr >/dev/null)
F2="$(cl login "$T/maria-phone2.sfkey" 'family password 1' | jq -r .access)"
[[ "$(XFF=192.0.2.7 cl POST /api/v1/me/password "$F" '{"current":"wrong one!!","new":"a new password 2"}' | jq .code)" == 403 ]] && ok "password change: the current one must be right" || bad "pw change without current"
[[ "$(cl POST /api/v1/me/password "$F" '{"current":"family password 1","new":"short"}' | jq .code)" == 400 ]] && ok "password change: at least 10 characters" || bad "short password accepted"
[[ "$(cl POST /api/v1/me/password "$F" '{"current":"family password 1","new":"a new password 2"}' | jq .code)" == 200 ]] \
  && [[ "$(cl GET /api/v1/me "$F" | jq .code)" == 200 && "$(cl GET /api/v1/me "$F2" | jq .code)" == 401 ]] \
  && ok "password changed: this device stays signed in, the others are signed out" || bad "pw change sessions"
[[ "$(XFF=192.0.2.7 cl login "$T/maria-phone2.sfkey" 'family password 1' | jq .code)" == 401 && "$(cl login "$T/maria-phone2.sfkey" 'a new password 2' | jq .code)" == 200 ]] \
  && ok "the new password signs in, the old one no longer" || bad "pw after change"
grep -q "password change failed" < <(gw audit 30) && grep -q "password changed" < <(gw audit 30) && ok "audit: password changes" || bad "pw audit"

echo "== the rest"
ch="$(curl -s -H 'Content-Type: application/json' -H 'Transfer-Encoding: chunked' --data-binary '{"user":"admin","device_id":"x"}' "$B/api/v1/auth/challenge" | jq -r '.challenge | length')"
[[ "$ch" -gt 20 ]] && ok "chunked request bodies read too" || bad "chunked body: $ch"
[[ "$(cl POST /api/v1/media/titles "$A" '{"q":1}' 'text/plain' | jq .code)" == 400 ]] && ok "JSON only" || bad "non-JSON accepted"
[[ "$(cl GET /api/v1/status "" | jq .code)" == 401 ]] && ok "no token: 401" || bad "no token"
echo "== the phone's background check (watch token)"
W="$(cl POST /api/v1/me/watch "$A" '{}' | jq -r .body.watch)"
[[ "$(cl GET /api/v1/status "$W" | jq .code)" == 200 && "$(cl GET /api/v1/alerts "$W" | jq .code)" == 200 ]] && ok "watch token: reads the status and the alerts" || bad "watch reads"
[[ "$(cl GET /api/v1/me "$W" | jq .code)" == 401 && "$(cl GET /api/v1/config "$W" | jq .code)" == 401 && "$(cl POST /api/v1/plan "$W" '{"set":{}}' | jq .code)" == 401 ]] \
  && ok "watch token: nothing else (no account, no config, no changes)" || bad "watch token too strong"
W2="$(cl POST /api/v1/me/watch "$A" '{}' | jq -r .body.watch)"
[[ "$(cl GET /api/v1/status "$W" | jq .code)" == 401 && "$(cl GET /api/v1/status "$W2" | jq .code)" == 200 ]] && ok "watch token: one per device (a new one replaces it)" || bad "watch replace"
[[ "$(cl POST /api/v1/me/watch "$F" '{}' | jq .code)" == 403 ]] && ok "watch token: admins only" || bad "family watch"
echo "== the NAS shares (read-only)"
mkdir -p "$T/nas/public/photos/2026" "$T/nas/secret"
printf 'hello' >"$T/nas/public/readme.txt"; printf 'JPEGDATA' >"$T/nas/public/photos/2026/a.jpg"; echo s >"$T/nas/secret/keys"
ln -s "$T/nas/secret" "$T/nas/public/escape"; ln -s /etc/hostname "$T/nas/public/host"; ln -s photos "$T/nas/public/pics"
r="$(cl GET /api/v1/files "$A")"
[[ "$(jq -c '.body' <<<"$r")" == '[{"name":"public","exists":true},{"name":"gone","exists":false}]' ]] && ok "files: the shares" || bad "shares: $r"
r="$(cl GET "/api/v1/files/public" "$A")"
[[ "$(jq -c '[.body.entries[] | .name]' <<<"$r")" == '["photos","pics","readme.txt"]' && "$(jq '.body.entries[] | select(.name == "readme.txt") | .size' <<<"$r")" == 5 ]] \
  && ok "files: folders first, sizes; links out of the share not shown, links inside are" || bad "list: $r"
[[ "$(cl GET "/api/v1/files/public?path=photos/2026" "$A" | jq -r '.body.entries[0].name + " " + .body.path')" == "a.jpg photos/2026" ]] && ok "files: a folder inside" || bad "subfolder"
for bad in "../secret" "escape" "photos/../../secret" "host"; do
  [[ "$(cl GET "/api/v1/files/public?path=$bad" "$A" | jq .code)" == 404 ]] || bad "files: $bad reachable"
done; ok "files: no way out of the share (.., links out)"
[[ "$(curl -s -H "Authorization: Bearer $A" "$B/api/v1/files/public/download?path=photos/2026/a.jpg")" == JPEGDATA ]] && ok "files: download" || bad "download"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $A" "$B/api/v1/files/public/download?path=escape/keys")" == 404 \
   && "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $A" "$B/api/v1/files/secret?path=")" == 404 ]] && ok "files: not through a link out, not another folder" || bad "download escape"
[[ "$(cl GET /api/v1/files "$F" | jq .code)" == 403 ]] && ok "files: admins only" || bad "family files"
echo "== people (add family from the app)"
r="$(cl POST /api/v1/users "$A" '{"name": "nonna", "role": "family"}')"
NPW="$(jq -r .body.password <<<"$r")"; jq '.body.keyfile' <<<"$r" >"$T/nonna.sfkey"
jq -e '.code == 200 and .body.user == "nonna" and .body.role == "family" and (.body.password | test("^[a-z0-9]{4}(-[a-z0-9]{4}){3}$")) and .body.keyfile.device == "phone" and (.body.keyfile.private_key | length) == 43' <<<"$r" >/dev/null \
  && ok "people: a family account with a password and a keyfile for her phone, once" || bad "add user: $r"
[[ "$(cl login "$T/nonna.sfkey" "$NPW" | jq -r .role)" == family ]] && ok "people: she signs in with them" || bad "nonna login"
! grep -q "$NPW" < <(sqlite3 "$T/gw.db" "SELECT * FROM users" 2>/dev/null) && ok "people: the server keeps only the password's hash" || bad "plain password stored"
[[ "$(cl POST /api/v1/users "$A" '{"name": "nonna"}' | jq .code)" == 409 && "$(cl POST /api/v1/users "$A" '{"name": "Bad Name"}' | jq .code)" == 400 ]] && ok "people: no duplicates, no bad names" || bad "user checks"
jq -e '.code == 200 and (.body[] | select(.name == "nonna") | .devices[0].name == "phone") and (.body[] | select(.you) | .name == "admin")' < <(cl GET /api/v1/users "$A") >/dev/null \
  && ok "people: the list, with their devices" || bad "users list"
r="$(cl POST /api/v1/users/nonna/device "$A" '{"device": "tablet"}')"
[[ "$(jq -r .body.keyfile.device <<<"$r")" == tablet && "$(cl POST /api/v1/users/nonna/device "$A" '{"device": "tablet"}' | jq .code)" == 409 ]] && ok "people: a keyfile for another device (one per name)" || bad "add device: $r"
P2="$(cl POST /api/v1/users/nonna/password "$A" '{}' | jq -r .body.password)"
[[ "$(XFF=10.7.7.7 cl login "$T/nonna.sfkey" "$NPW" | jq .code)" == 401 && "$(cl login "$T/nonna.sfkey" "$P2" | jq .code)" == 200 ]] && ok "people: a new password (the old one stops working)" || bad "password reset"
[[ "$(cl POST /api/v1/users/admin/password "$A" '{}' | jq .code)" == 400 && "$(cl POST /api/v1/users/admin/remove "$A" '{}' | jq .code)" == 400 ]] && ok "people: not your own password or account from here" || bad "self checks"
[[ "$(cl POST /api/v1/users/nonna/device/phone/revoke "$A" '{}' | jq .code)" == 200 && "$(XFF=10.7.7.8 cl login "$T/nonna.sfkey" "$P2" | jq .code)" == 401 ]] && ok "people: revoke a device (it cannot sign in)" || bad "revoke device"
[[ "$(cl POST /api/v1/users/nonna/remove "$A" '{}' | jq .code)" == 200 && "$(cl GET /api/v1/users "$A" | jq '[.body[] | select(.name == "nonna")] | length')" == 0 ]] && ok "people: remove someone" || bad "remove user"
[[ "$(cl GET /api/v1/users "$F" | jq .code)" == 403 && "$(cl POST /api/v1/users "$F" '{"name": "x"}' | jq .code)" == 403 ]] && ok "people: admins only" || bad "family manages users"
grep -q "user added  nonna (family), device phone" < <(gw audit 300) && ok "people: in the audit log" || bad "users audit"
echo "== history (the app's charts)"
mkdir -p "$T/proc/net"
echo "2.00 1.50 1.00 3/400 12345" >"$T/proc/loadavg"
printf 'MemTotal:       8000000 kB\nMemFree:         500000 kB\nMemAvailable:   2000000 kB\n' >"$T/proc/meminfo"
nd() { printf 'Inter-|   Receive                            |  Transmit\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\n    lo: 999999 1 0 0 0 0 0 0 999999 1 0 0 0 0 0 0\n  eth0: %s 10 0 0 0 0 0 0 %s 10 0 0 0 0 0 0\ndocker0: 777777 1 0 0 0 0 0 0 777777 1 0 0 0 0 0 0\n' "$1" "$2" >"$T/proc/net/dev"; }
nd 1000000 500000
"$PY" - "$HERE/gateway/sf-gateway" <<'EOS' >"$T/hist.out"
import importlib.machinery, importlib.util, sys, time
loader = importlib.machinery.SourceFileLoader("sfgw", sys.argv[1]); spec = importlib.util.spec_from_loader("sfgw", loader)
g = importlib.util.module_from_spec(spec); loader.exec_module(g)
now = int(time.time()) - 600
g.history_sample(now)
nd = open(g.CFG["proc"] + "/net/dev").read().replace("1000000 10", "1300000 10").replace("500000 10", "560000 10")
open(g.CFG["proc"] + "/net/dev", "w").write(nd)
s = g.history_sample(now + 300)
print(round(s["cpu"]), round(s["mem"]), int(s["rx"]), int(s["tx"]))
EOS
cores="$("$PY" -c 'import os; print(os.cpu_count())')"
[[ "$(cat "$T/hist.out")" == "$(( 200 / cores )) 75 1000 200" ]] && ok "history: CPU from the load and the cores, memory used, network per second (loopback and Docker left out)" || bad "sample: $(cat "$T/hist.out") (cores $cores)"
r="$(cl GET "/api/v1/history?hours=24" "$A")"
jq -e '.code == 200 and (.body.points | length) == 2 and .body.points[1].rx == 1000 and .body.points[0].rx == null and (.body.points[0] | has("cpu_max"))' <<<"$r" >/dev/null \
  && ok "history: the last day's samples (the first one has no traffic rate yet)" || bad "history: $r"
[[ "$(cl GET "/api/v1/history?hours=5" "$A" | jq .code)" == 400 && "$(cl GET /api/v1/history "$F" | jq .code)" == 403 ]] && ok "history: 6, 24, 168 or 720 hours; admins only" || bad "history checks"
jq -e '.hours == 24 and (.points | length) == 2 and .every_seconds > 0' < <(gw history 24) >/dev/null && ok "sf-gateway history: the same samples, as JSON (for the MCP server)" || bad "history cli: $(gw history 24 | head -5)"
jq -e 'map(.name) | index("admin") != null' < <(gw user list --json) >/dev/null && ! grep -qiE '"(pw|pub|private_key|password)"' < <(gw user list --json) \
  && jq -e '.[0] | has("action") and has("at")' < <(gw audit 3 --json) >/dev/null && ok "sf-gateway user list / audit --json: people and devices (no keys, no passwords), the audit" || bad "cli json: $(gw user list --json | head -5)"
echo "== backups (what the app shows)"
mkdir -p "$T/bstate"; printf '{"at": 1798240000, "ok": true, "snapshots": 12, "last": "2026-12-26T03:00:12Z", "size": 5368709120}\n' >"$T/bstate/status.json"
printf '#!/bin/sh\ncase "$5 $3" in\n  *"serverforge-backup.service Result") echo success ;;\n  *"serverforge-backup.service ExecMainExitTimestamp") echo "Sat 2026-12-26 03:04:10 CET" ;;\n  *"serverforge-backup.timer NextElapseUSecRealtime") echo "Sun 2026-12-27 03:00:00 CET" ;;\nesac\n' >"$T/fake-systemctl"; chmod +x "$T/fake-systemctl"
printf 'RESTIC_REPOSITORY=rest:https://backup:s3cretpass@nas.example.org:8000/forge\nRESTIC_PASSWORD_FILE=/etc/restic/password\n' >"$T/restic.env"
r="$(cl GET /api/v1/backups "$A")"
jq -e '.body | .configured and .kind == "rest" and .where == "nas.example.org" and .offsite and .result == "success" and .status.snapshots == 12 and (.next_run | startswith("Sun"))' <<<"$r" >/dev/null \
  && ! grep -q "s3cretpass" <<<"$r" && ok "backups: off-site (rest, its host only: no password), the last run, the next, what the repository holds" || bad "backups: $r"
printf 'RESTIC_REPOSITORY=/var/backups/restic-repo\n' >"$T/restic.env"
jq -e '.kind == "local"' < <(gw backups) >/dev/null && ok "sf-gateway backups: the same, as JSON (for the MCP server)" || bad "backups cli"
[[ "$(cl GET /api/v1/backups "$A" | jq -c '.body | [.kind, .offsite]')" == '["local",false]' && "$(cl GET /api/v1/backups "$F" | jq .code)" == 403 ]] \
  && ok "backups: a local repository is not off-site; admins only" || bad "local backups"
echo "== an off-site target for the backups (the app's wizard)"
printf '# my own line\nFOO=bar\n' >"$T/restic.env.local"
r="$(cl POST /api/v1/backups/target "$A" '{"kind":"b2","bucket":"my-backups","key_id":"0012345abcdef0000000001","key":"K001abcdefghijklmnopqrstuvwxyz0123"}')"
[[ "$(jq -r '.body.set.RESTIC_REPOSITORY' <<<"$r")" == b2:my-backups:* && "$(jq -r '.body.modules[0]' <<<"$r")" == backup ]] && grep -qx "B2_ACCOUNT_KEY=K001abcdefghijklmnopqrstuvwxyz0123" "$T/restic.env.local" \
  && grep -qx "FOO=bar" "$T/restic.env.local" && [[ "$(stat -c %a "$T/restic.env.local")" == 600 ]] && ! grep -q "K001abc" < <(gw audit 5) \
  && ok "B2: its keys in env.local (0600, your own lines kept, never in the audit); the repository for a plan" || bad "b2 target: $r"
cl POST /api/v1/backups/target "$A" '{"kind":"s3","endpoint":"s3.eu-central-1.example.com","bucket":"forge","access_key":"AKIAEXAMPLE123","secret_key":"secretsecretsecret123"}' >/dev/null
! grep -q B2_ACCOUNT "$T/restic.env.local" && grep -qx "AWS_ACCESS_KEY_ID=AKIAEXAMPLE123" "$T/restic.env.local" && [[ "$(grep -c '>>> serverforge backup target' "$T/restic.env.local")" == 1 ]] \
  && ok "S3: replaces the earlier target's keys (one block of ours)" || bad "s3 target: $(cat "$T/restic.env.local")"
ssh-keygen -q -t ed25519 -N "" -f "$T/friendkey"; printf '#!/bin/sh\nprintf "friend.example.org %%s\\n" "$(cut -d" " -f1,2 %s)"\n' "$T/friendkey.pub" >"$T/fake-keyscan"
printf '#!/bin/sh\n[ -e "%s/authorized" ] || { echo "Permission denied (publickey)." >&2; exit 1; }\nexit 0\n' "$T" >"$T/fake-sftp"; chmod +x "$T/fake-keyscan" "$T/fake-sftp"
FP="$(ssh-keygen -lf "$T/friendkey.pub" | awk '{print $2}')"
r="$(cl POST /api/v1/backups/target "$A" '{"kind":"sftp","host":"friend.example.org","user":"backup","path":"/srv/backups/forge"}')"
[[ "$(jq -r '.body.public_key' <<<"$r")" == ssh-ed25519* && "$(jq -r '.body.fingerprints[0]' <<<"$r")" == "$FP" && "$(stat -c %a "$T/rootssh/serverforge-backup")" == 600 ]] \
  && ok "SFTP, step 1: a key of this server's own (its public half shown), the friend's server fingerprint" || bad "sftp prepare: $r"
[[ "$(cl POST /api/v1/backups/target "$A" '{"kind":"sftp","host":"friend.example.org","user":"backup","path":"/srv/backups/forge","step":"save","fingerprint":"SHA256:wrong"}' | jq .code)" == 409 ]] \
  && ok "a fingerprint that is not the server's: refused" || bad "wrong fingerprint accepted"
r="$(cl POST /api/v1/backups/target "$A" "{\"kind\":\"sftp\",\"host\":\"friend.example.org\",\"user\":\"backup\",\"path\":\"/srv/backups/forge\",\"step\":\"save\",\"fingerprint\":\"$FP\"}")"
[[ "$(jq .code <<<"$r")" == 409 && "$(jq -r .body.error <<<"$r")" == *"authorized_keys"* ]] && ok "the key not on their server yet: says so" || bad "sftp unauthorized: $r"
touch "$T/authorized"
r="$(cl POST /api/v1/backups/target "$A" "{\"kind\":\"sftp\",\"host\":\"friend.example.org\",\"user\":\"backup\",\"path\":\"/srv/backups/forge\",\"step\":\"save\",\"fingerprint\":\"$FP\"}")"
[[ "$(jq -r .body.set.RESTIC_REPOSITORY <<<"$r")" == "sftp:serverforge-backup:/srv/backups/forge" ]] && grep -q "^friend.example.org ssh-ed25519" "$T/rootssh/known_hosts" \
  && grep -q "HostName friend.example.org" "$T/rootssh/config" && grep -q "StrictHostKeyChecking yes" "$T/rootssh/config" && grep -qx "    UserKnownHostsFile $T/rootssh/known_hosts" "$T/rootssh/config" \
  && ok "SFTP, saved: its host key known (the confirmed one), an alias with this server's key, the repository for a plan" || bad "sftp save: $r $(cat "$T/rootssh/config" 2>/dev/null)"
[[ "$(cl POST /api/v1/backups/target "$A" '{"kind":"b2","bucket":"x","key_id":"k","key":"k"}' | jq .code)" == 400 && "$(cl POST /api/v1/backups/target "$F" '{"kind":"b2"}' | jq .code)" == 403 ]] \
  && ok "bad values refused; admins only" || bad "target validation"
echo "== SSH from the app"
mkdir -p "$T/home/.ssh" "$T/sshetc"
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB me@laptop" >"$T/home/.ssh/authorized_keys"
"$PY" - "$T/sshetc/ssh_host_ed25519_key.pub" >"$T/hostfp" <<'EOS'
import base64, hashlib, sys
blob = b"\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20" + bytes(range(32))
open(sys.argv[1], "w").write("ssh-ed25519 " + base64.b64encode(blob).decode() + " root@box\n")
print("SHA256:" + base64.b64encode(hashlib.sha256(blob).digest()).decode().rstrip("="))
EOS
cat >"$T/sshd.py" <<'EOS'
import socket, sys, threading
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen()
def serve(c):
    c.sendall(b"SSH-2.0-fake\r\n")
    while (b := c.recv(65536)):
        c.sendall(b.upper())
    c.close()
while True:
    threading.Thread(target=serve, args=(s.accept()[0],), daemon=True).start()
EOS
"$PY" "$T/sshd.py" "$SP" & SSHD=$!
cat >"$T/ws.py" <<'EOS'
import base64, os, socket, struct, sys
host, port, tok = "127.0.0.1", int(sys.argv[1]), sys.argv[2]
s = socket.create_connection((host, port), timeout=10)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall(f"GET /api/v1/ssh/connect HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer {tok}\r\n\r\n".encode())
head = b""
while b"\r\n\r\n" not in head: head += s.recv(1)
status = head.split(b" ")[1].decode()
if status != "101": print(status); sys.exit(0)
f = s.makefile("rb")
def frame():
    h = f.read(2); n = h[1] & 0x7F
    if n == 126: n = struct.unpack(">H", f.read(2))[0]
    elif n == 127: n = struct.unpack(">Q", f.read(8))[0]
    return h[0] & 0x0F, f.read(n)
def send(op, data):
    m = os.urandom(4); n = len(data)
    s.sendall(bytes([0x80 | op]) + (bytes([0x80 | n]) if n < 126 else bytes([0x80 | 126]) + struct.pack(">H", n) if n < 65536 else bytes([0x80 | 127]) + struct.pack(">Q", n)) + m + bytes(b ^ m[i % 4] for i, b in enumerate(data)))
out = []
op, d = frame(); out.append(d)                      # the server's banner, as sshd sends it
send(2, b"hello sshd"); op, d = frame(); out.append(d)
send(2, b"x" * 70000); got = b""
while len(got) < 70000: op, d = frame(); got += d
out.append(b"big ok" if got == b"X" * 70000 else b"big bad")
send(9, b"p"); op, d = frame(); out.append(b"pong" if op == 10 and d == b"p" else b"no pong")
send(8, b""); print(status, b"|".join(out).decode().replace("\r\n", ""))
EOS
MA="$F"   # maria, still signed in on the device that changed her password
r="$(cl GET /api/v1/ssh "$A")"
jq -e --arg fp "$(cat "$T/hostfp")" '.code == 200 and .body.user == "admin" and .body.key_authorized == false and .body.host_keys[0].sha256 == $fp' <<<"$r" >/dev/null \
  && ok "ssh: the account, and the host key fingerprints to check" || bad "ssh info: $r"
[[ "$(cl GET /api/v1/ssh "$MA" | jq .code)" == 403 ]] && ok "ssh: admins only" || bad "family got ssh"
PUB="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
[[ "$(XFF=10.9.9.9 cl POST /api/v1/ssh/key "$A" "{\"public_key\": \"$PUB\", \"password\": \"nope nope nope\"}" | jq .code)" == 403 ]] && ok "ssh key: the password again first" || bad "key without password"
[[ "$(cl POST /api/v1/ssh/key "$A" '{"public_key": "ssh-rsa AAAAB3Nza", "password": "correct horse battery"}' | jq .code)" == 400 ]] && ok "ssh key: ed25519 only" || bad "rsa key accepted"
[[ "$(cl POST /api/v1/ssh/key "$A" "{\"public_key\": \"$PUB phone\", \"password\": \"correct horse battery\"}" | jq .code)" == 200 ]] \
  && grep -qx "from=\"127.0.0.1,::1\",no-agent-forwarding,no-X11-forwarding,no-port-forwarding $PUB serverforge-app:$(jq -r .device_id "$K")" "$T/home/.ssh/authorized_keys" \
  && grep -q "me@laptop" "$T/home/.ssh/authorized_keys" && [[ "$(stat -c %a "$T/home/.ssh/authorized_keys")" == 600 ]] \
  && ok "ssh key: added for this device, accepted only through the gateway, the other keys untouched" || bad "ssh key: $(cat "$T/home/.ssh/authorized_keys")"
cl POST /api/v1/ssh/key "$A" "{\"public_key\": \"$PUB\", \"password\": \"correct horse battery\"}" >/dev/null
[[ "$(grep -c serverforge-app "$T/home/.ssh/authorized_keys")" == 1 && "$(cl GET /api/v1/ssh "$A" | jq .body.key_authorized)" == true ]] && ok "ssh key: one line per device (replaced, not added twice)" || bad "duplicate key lines"
r="$("$PY" "$T/ws.py" "$GP" "$A")"
[[ "$r" == "101 SSH-2.0-fake|HELLO SSHD|big ok|pong" ]] && ok "ssh: the WebSocket carries the bytes both ways (64 KiB+ frames, ping)" || bad "ws: $r"
[[ "$("$PY" "$T/ws.py" "$GP" "$MA")" == 403 && "$("$PY" "$T/ws.py" "$GP" "nope")" == 401 ]] && ok "ssh: no relay for family accounts or without a token" || bad "relay not guarded"
sleep 0.3; grep -q "ssh closed.*10 bytes up" < <(gw audit 80) && ok "ssh: sessions in the audit log, with their size" || bad "ssh audit: $(gw audit 80 | grep ssh)"
echo "== add-ons"
mkdir -p "$T/shipped/demo/actions" "$T/own/other/actions" "$T/own/loose/actions" "$T/shipped/nojson"
touch "$T/shipped/nojson/module.sh"
for d in "$T/shipped/demo" "$T/own/other" "$T/own/loose"; do n="${d##*/}"; echo "# $n" >"$d/module.sh"
  printf '{"name": "%s", "title": "%s", "icon": "bolt", "panel": {"status": "status", "logs": "logs", "tabs": [{"title": "Files", "blocks": [{"type": "list", "source": "status", "download": "file"}]}], "actions": [{"id": "hello", "label": "Hello", "input": {"label": "Name", "pattern": "^[a-z]{1,10}$"}}, {"id": "boom", "label": "Boom"}, {"id": "../x", "label": "bad"}]}}\n' "$n" "${n^}" >"$d/addon.json"
  printf '#!/bin/sh\ncase "$SF_INPUT" in good.bin) echo "%s/files/good.bin" ;; other.bin) echo "/etc/hostname" ;; *) echo "no such file" >&2; exit 1 ;; esac\n' "$d" >"$d/actions/file"
  mkdir -p "$d/files"; printf 'BINARY\001DATA' >"$d/files/good.bin"
  printf '#!/bin/sh\necho "{\\"state\\": \\"running\\", \\"summary\\": \\"fine\\", \\"facts\\": [{\\"label\\": \\"Input\\", \\"value\\": \\"$SF_INPUT\\"}]}"\n' >"$d/actions/status"
  printf '#!/bin/sh\necho "hello $SF_INPUT from $SF_ADDON"\n' >"$d/actions/hello"
  printf '#!/bin/sh\necho "it went wrong" >&2; exit 3\n' >"$d/actions/boom"
  printf '#!/bin/sh\necho secret\n' >"$d/actions/hidden"
  printf '#!/bin/sh\necho log line\n' >"$d/actions/logs"
  chmod 755 "$d/actions/"*; done
chmod 755 "$T/own" "$T/own"/*; chmod 644 "$T/own"/*/addon.json "$T/own"/*/module.sh; chmod g+w "$T/own/loose/addon.json"
r="$(cl GET /api/v1/addons "$A")"
jq -e '.code == 200 and ([.body[].name] == ["demo", "other"]) and (.body[0].installed == true) and (.body[1].installed == false) and .body[0].icon == "bolt"' <<<"$r" >/dev/null \
  && ok "add-ons: listed with whether this server runs them; one others could write to (and one without addon.json) left out" || bad "addons list: $r"
r="$(cl GET /api/v1/addons/demo "$A")"
jq -e '.code == 200 and .body.status.summary == "fine" and ([.body.panel.actions[].id] == ["hello", "boom"])' <<<"$r" >/dev/null \
  && ok "add-on: its panel (only valid action ids) and its live status" || bad "addon: $r"
[[ "$(cl POST /api/v1/addons/demo/actions/hello "$A" '{"input": "maria"}' | jq -r .body.output)" == "hello maria from demo" ]] && ok "action: runs with its input" || bad "hello"
[[ "$(cl POST /api/v1/addons/demo/actions/hello "$A" '{"input": "Maria; rm"}' | jq .code)" == 400 ]] && ok "action: input outside its pattern refused" || bad "pattern"
[[ "$(cl POST /api/v1/addons/demo/actions/boom "$A" '{}' | jq -r '"\(.code) \(.body.error)"')" == "409 it went wrong" ]] && ok "action: a failure comes back with its message" || bad "boom"
[[ "$(cl POST /api/v1/addons/demo/actions/hidden "$A" '{}' | jq .code)" == 404 ]] && ok "action: only what addon.json lists runs" || bad "unlisted action ran"
[[ "$(cl POST /api/v1/addons/demo/actions/logs "$A" '{}' | jq -r .body.output)" == "log line" ]] && ok "action: the panel's log" || bad "logs"
[[ "$(cl POST /api/v1/addons/other/actions/hello "$A" '{"input": "x"}' | jq .code)" == 409 ]] && ok "action: not before the add-on is set up (in MODULES)" || bad "not installed"
[[ "$(cl GET /api/v1/addons "$F" | jq .code)" == 403 && "$(cl GET /api/v1/addons/loose "$A" | jq .code)" == 404 ]] && ok "add-ons: admins only; untrusted ones do not exist" || bad "addon guards"
dl() { curl -s -o "$T/dl.out" -w '%{http_code}' -H "Authorization: Bearer $A" "$B/api/v1/addons/demo/download/$1?item=$2"; }
[[ "$(dl file good.bin)" == 200 && "$(cat "$T/dl.out")" == "$(printf 'BINARY\001DATA')" ]] && ok "download: a file a list offers, sent as it is" || bad "download: $(cat "$T/dl.out")"
[[ "$(dl file other.bin)" == 404 && "$(dl file ../x)" == 400 && "$(dl hello good.bin)" == 404 ]] \
  && ok "download: only the item's own file, a plain name, and only from a list's download action" || bad "download guards"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $F" "$B/api/v1/addons/demo/download/file?item=good.bin")" == 403 ]] && ok "download: admins only" || bad "family download"
grep -q "addon demo hello.*maria ok" < <(gw audit 80) && ok "actions in the audit log" || bad "addon audit"
echo "== installing add-ons from Git"
mkdir -p "$T/repos/weather/actions" "$T/repos/nested/stuff/actions" "$T/repos/linky" "$T/repos/clash"
for r in weather nested/stuff linky clash; do n="${r##*/}"; [[ "$r" == nested/stuff ]] && n=stuff; [[ "$r" == clash ]] && n=ssh
  printf '#!/usr/bin/env bash\n# %s: a test add-on\nmodule_%s() { log hi; }\n' "$n" "$n" >"$T/repos/$r/module.sh"
  printf '{"name": "%s", "title": "%s", "panel": {"status": "status", "actions": []}}\n' "$n" "${n^}" >"$T/repos/$r/addon.json"; done
printf '#!/bin/sh\necho "{\\"state\\": \\"running\\"}"\n' >"$T/repos/weather/actions/status"; chmod 755 "$T/repos/weather/actions/status"
echo "readme" >"$T/repos/nested/README"; ln -s /etc/passwd "$T/repos/linky/evil"
cat >"$T/fake-git" <<EOS
#!/usr/bin/env bash
# clone ... -- URL DIR: copies the repo named by the URL's last part from $T/repos; -C DIR rev-parse HEAD
if [[ "\$1" == -C ]]; then echo 0123456789abcdef0123456789abcdef01234567; exit 0; fi
url="\${@: -2:1}" dir="\${@: -1}"; name="\${url##*/}"; name="\${name%.git}"
[[ -d "$T/repos/\$name" ]] || { echo "fatal: repository '\$url' not found" >&2; exit 128; }
cp -a "$T/repos/\$name" "\$dir" && mkdir -p "\$dir/.git"
EOS
chmod +x "$T/fake-git"
[[ "$(cl POST /api/v1/addons/preview "$A" '{"url": "http://example.org/x/weather"}' | jq .code)" == 400 ]] && ok "add-on from Git: https only" || bad "http url accepted"
[[ "$(cl POST /api/v1/addons/preview "$A" '{"url": "https://example.org/x/nope"}' | jq -r .body.error)" == *"not found"* ]] && ok "add-on from Git: git's error comes back" || bad "missing repo"
r="$(cl POST /api/v1/addons/preview "$A" '{"url": "https://example.org/x/weather"}')"
PT="$(jq -r .body.token <<<"$r")"
jq -e '.code == 200 and .body.name == "weather" and .body.replaces == false and (.body.commit | length) == 40
       and (.body.files[] | select(.path == "module.sh") | .text | contains("module_weather"))
       and (.body.files[] | select(.path == "actions/status") | .executable)' <<<"$r" >/dev/null \
  && ok "preview: the add-on, its commit, every file with its text" || bad "preview: $r"
[[ ! -e "$T/own/weather" ]] && ok "preview: nothing installed yet" || bad "installed on preview"
[[ "$(cl POST /api/v1/addons/install "$A" '{"token": "nope"}' | jq .code)" == 409 ]] && ok "install: only with a preview's token" || bad "install without preview"
[[ "$(cl POST /api/v1/addons/install "$F" "{\"token\": \"$PT\"}" | jq .code)" == 403 ]] && ok "install: admins only" || bad "family installed"
r="$(cl POST /api/v1/addons/install "$A" "{\"token\": \"$PT\"}")"
[[ "$(jq .code <<<"$r")" == 200 && -f "$T/own/weather/module.sh" && "$(stat -c %a "$T/own/weather/module.sh")" == 644 && "$(stat -c %a "$T/own/weather/actions/status")" == 755 \
   && "$(stat -c %a "$T/own/weather")" == 755 && ! -e "$T/own/weather/.git" && "$(jq -r .url "$T/own/weather/.source.json")" == "https://example.org/x/weather" ]] \
  && ok "install: in your own add-ons, not writable by others, actions executable, where it came from recorded" || bad "install: $r $(ls -la "$T/own/weather" 2>&1)"
[[ "$(cl POST /api/v1/addons/install "$A" "{\"token\": \"$PT\"}" | jq .code)" == 409 ]] && ok "install: a preview installs once" || bad "token reused"
jq -e '.body[] | select(.name == "weather") | .own == true and .installed == false and .source.commit == "0123456789abcdef0123456789abcdef01234567"' < <(cl GET /api/v1/addons "$A") >/dev/null \
  && ok "listed: your own, not set up yet, with its source" || bad "weather not listed"
PT="$(cl POST /api/v1/addons/preview "$A" '{"url": "https://example.org/x/weather"}' | jq -r .body.token)"
[[ "$(cl POST /api/v1/addons/install "$A" "{\"token\": \"$PT\"}" | jq .code)" == 200 ]] && compgen -G "$T/addon-backups/weather-*" >/dev/null \
  && ok "update: the version it replaces is kept" || bad "update backup"
[[ "$(cl POST /api/v1/addons/preview "$A" '{"url": "https://example.org/x/nested"}' | jq -r .body.name)" == stuff ]] && ok "preview: an add-on in one folder of the repository" || bad "nested"
[[ "$(cl POST /api/v1/addons/preview "$A" '{"url": "https://example.org/x/linky"}' | jq -r .body.error)" == *"symbolic link"* ]] && ok "preview: no symbolic links" || bad "symlink accepted"
[[ "$(cl POST /api/v1/addons/preview "$A" '{"url": "https://example.org/x/clash"}' | jq -r .body.error)" == *"already a module"* ]] && ok "preview: not the name of a built-in module" || bad "clash accepted"
[[ "$(cl POST /api/v1/addons/demo/uninstall "$A" '{}' | jq .code)" == 404 ]] && ok "uninstall: not the shipped ones" || bad "shipped uninstalled"
[[ "$(cl POST /api/v1/addons/weather/uninstall "$A" '{}' | jq .code)" == 200 && ! -e "$T/own/weather" && "$(compgen -G "$T/addon-backups/weather-*" | wc -l)" -ge 1 ]] \
  && ok "uninstall: gone from your add-ons, kept in the backups" || bad "uninstall"
grep -q "addon installed  weather https://example.org/x/weather 0123456789ab" < <(gw audit 200) && ok "installs in the audit log, with where from and the commit" || bad "install audit"
(cd "$T" && gw device revoke admin phone >/dev/null)
! grep -q serverforge-app "$T/home/.ssh/authorized_keys" && grep -q "me@laptop" "$T/home/.ssh/authorized_keys" && ok "revoked device: its SSH key goes too" || bad "ssh key survived revoke"
[[ "$(cl GET /api/v1/me "$A" | jq .code)" == 401 && "$(cl GET /api/v1/status "$W2" | jq .code)" == 401 && "$(cl login "$K" 'correct horse battery' | jq .code)" == 401 ]] && ok "revoked device: its tokens (the watch token too) die, it cannot sign in" || bad "revoked device still works"
[[ "$(cl login "$T/admin-laptop.sfkey" 'correct horse battery' | jq .code)" == 200 ]] && ok "the user's other devices keep working" || bad "other device"
gw audit 500 >"$T/audit.txt"; grep -q 'login failed' "$T/audit.txt" && grep -q ' apply ' "$T/audit.txt" && grep -q 'media titles' "$T/audit.txt" && ok "audit: logins, failures, changes, requests" || bad "audit: $(cat "$T/audit.txt")"
for _ in $(seq 1 9); do cl login "$T/admin-laptop.sfkey" 'nope nope nope' >/dev/null; done
[[ "$(cl login "$T/admin-laptop.sfkey" 'correct horse battery' | jq .code)" == 429 ]] && ok "8 failures: even the right login waits (429)" || bad "no rate limit"
echo "== the module"
mkdir -p "$T/mod/bin" "$T/mod/root/var/lib/caddy/.local/share/caddy/pki/authorities/local"
openssl req -x509 -newkey ed25519 -nodes -keyout "$T/mod/ca.key" -subj "/CN=Caddy Local Authority" -days 3 \
  -out "$T/mod/root/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt" 2>/dev/null
CA="$(openssl x509 -in "$T/mod/root/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt" -outform DER | sha256sum | cut -d' ' -f1)"
run_mod() (
  set -Eeuo pipefail
  export PATH="$T/mod/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/mod/backups" CURRENT_MODULE=gateway
  export GATEWAY_ROOT="$T/mod/root" GATEWAY_PY="$PY" SF_BACKUP_D="$T/mod/backup.d" CADDY_DIR="$T/mod/caddy" GATEWAY_CA_WAIT=0
  export MODULES="media,sso,dns,gateway" DNS_DOMAIN="home.example" LOCAL_HTTPS="yes" MEDIA_SERVICES="jellyfin,sonarr"
  unset SF_GATEWAY_CONFIG
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"
  # shellcheck disable=SC1091
  . "$HERE/modules/gateway.sh"
  module_gateway
)
M="$T/mod/root/etc/serverforge/gateway"
set +e; run_mod GATEWAY_USERS="admin:admin maria:family" GATEWAY_DEVICES="admin:phone maria:tablet" >"$T/mod1.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] && ok "module: runs" || { bad "module rc=$rc"; tail -5 "$T/mod1.log"; }
j="$M/gateway.json"
[[ "$(jq -r .server_url "$j")" == https://gateway.home.example && "$(jq -r .ca_sha256 "$j")" == "$CA" ]] && ok "the app's address at home, and the local CA pinned by fingerprint" || bad "config: $(cat "$j")"
[[ "$(jq -r '.services[] | select(.name=="sonarr") | "\(.family) \(.auth)"' "$j")" == "false authelia" && "$(jq -r '.services[] | select(.name=="jellyfin") | "\(.family) \(.auth)"' "$j")" == "true own" ]] \
  && ! jq -e '.services[] | select(.name=="gateway")' "$j" >/dev/null && ok "services: Authelia-guarded admin apps, family apps marked" || bad "services: $(jq -c .services "$j")"
[[ "$(jq -r .ca_file "$j")" == */root.crt ]] && ok "the CA's file for /api/v1/ca" || bad "ca_file"
[[ "$(jq -r .sso_host "$j")" == auth.home.example ]] && ok "Authelia's address for the session hand-over" || bad "sso_host"
[[ "$(stat -c %a "$M/passwords.env")" == 600 && "$(grep -c _PASSWORD= "$M/passwords.env")" == 2 ]] && ok "two accounts, passwords root-only (0600)" || bad "passwords"
! grep -q "$(cut -d= -f2 "$M/passwords.env" | head -1)" "$T/mod1.log" && ok "no password in the log" || bad "password logged"
[[ "$(jq -r .ca_sha256 "$M/keys/maria-tablet.sfkey")" == "$CA" && "$(stat -c %a "$M/keys/admin-phone.sfkey")" == 600 ]] && ok "a keyfile per device, carrying the CA fingerprint, 0600" || bad "keyfiles"
SF_GATEWAY_CONFIG="$j" gw user list >"$T/users.txt"; grep -q '^maria  *family' "$T/users.txt" && ok "roles as configured" || bad "users: $(cat "$T/users.txt")"
cp "$M/keys/admin-phone.sfkey" "$T/kf.before"; cp "$M/passwords.env" "$T/pw.before"
set +e; run_mod GATEWAY_USERS="admin:admin maria:family" GATEWAY_DEVICES="admin:phone maria:tablet" >"$T/mod2.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] && cmp -s "$T/kf.before" "$M/keys/admin-phone.sfkey" && cmp -s "$T/pw.before" "$M/passwords.env" && ok "second run: no new passwords or keys" || bad "re-run changed accounts"
SF_GATEWAY_CONFIG="$j" gw device revoke maria tablet >/dev/null; rm "$M/keys/maria-tablet.sfkey"
set +e; run_mod GATEWAY_USERS="admin:admin maria:family" GATEWAY_DEVICES="admin:phone maria:tablet" >"$T/mod3.log" 2>&1; set -e
[[ ! -e "$M/keys/maria-tablet.sfkey" ]] && grep -q "was revoked" "$T/mod3.log" && ok "a revoked device is not brought back by a re-run" || bad "revoked device recreated"
rm -f "$T/mod/root/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt"
set +e; run_mod GATEWAY_USERS="admin:admin" GATEWAY_DEVICES="admin:laptop" >"$T/mod4.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 && ! -e "$M/keys/admin-laptop.sfkey" ]] && grep -q "keyfiles wait" "$T/mod4.log" && ok "no local CA yet: keyfiles wait (no unusable keys)" || bad "keyfile without CA"
set +e; run_mod GATEWAY_USERS="Admin:root" >/dev/null 2>&1; r1=$?; run_mod GATEWAY_DEVICES="bob:phone" >/dev/null 2>&1; r2=$?; set -e
[[ $r1 -ne 0 && $r2 -ne 0 ]] && ok "bad accounts and devices of unknown users refused" || bad "validation"
steps="$( . "$HERE/lib/common.sh"; . "$HERE/lib/steps.sh"; GATEWAY_ROOT="$T/mod/root"; DNS_DOMAIN=home.example; LOCAL_HTTPS=yes; step_note() { cat; }; steps_gateway )"
grep -q "admin-phone.sfkey" <<<"$steps" && grep -q "passwords.env" <<<"$steps" && ok "steps: keyfiles still to hand over, where the passwords are" || bad "steps: $steps"
undoc="$("$PY" - "$HERE" <<'EOP'
import json, re, sys
spec = json.load(open(sys.argv[1] + "/schema/gateway.openapi.json"))
src = open(sys.argv[1] + "/gateway/sf-gateway").read()
print(" ".join(sorted(set(re.findall(r'p == "(/api/v1/[^"]+)"', src)) - set(spec["paths"]))))
EOP
)"
[[ -z "$undoc" ]] && ok "every route is in schema/gateway.openapi.json" || bad "not in the OpenAPI spec: $undoc"
[[ $fail -eq 0 ]] && echo "GATEWAY TESTS PASSED" || { echo "GATEWAY TESTS FAILED"; tail -5 "$T/gw.log"; exit 1; }
