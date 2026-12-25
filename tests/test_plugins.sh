#!/usr/bin/env bash
# sf-plugins and the plugins module against fakes (Jellyfin and qBittorrent over HTTP, docker for Navidrome
# and Nextcloud, cscli): list, install, remove, enable, settings, records in /etc/serverforge/plugins that
# the next run installs again, Navidrome plugins only with their SHA-256, https only, the module's checks.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PY="${SF_TEST_PY:-python3}"
T="$(mktemp -d)"
trap 'kill "${FK:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
FP="$("$PY" -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
mkdir -p "$T/bin" "$T/media" "$T/nd/plugins" "$T/etc"
printf 'JF_USER=jfadmin\nJF_PASS=jfpw\nQBIT_USER=qb\nQBIT_PASS=qbpw\n' >"$T/media/credentials.env"

# ---- fake Jellyfin + qBittorrent
cat >"$T/fake.py" <<'EOS'
import json, re, sys, http.server, urllib.parse
log = open(sys.argv[2], "a")
S = {"plugins": [{"Name": "AudioDB", "Version": "12.4.0.0", "Id": "aaa1", "Status": "Active", "CanUninstall": False, "ConfigurationFileName": "a.xml"}],
     "conf": {"aaa1": {"ApiKey": "", "Limit": 5}}, "qb": [{"name": "eztv", "fullName": "EZTV", "version": "1.1", "enabled": True, "url": "https://x/eztv.py"}]}
PKGS = [{"name": "Fanart", "guid": "fff1", "category": "Movies", "overview": "art", "versions": [{"version": "14.0.0.0", "repositoryUrl": "https://repo"}, {"version": "15.0.0.0", "repositoryUrl": "https://repo"}]},
        {"name": "Intro Skipper", "guid": "iii1", "category": "Shows", "versions": [{"version": "1.2.0.0", "repositoryUrl": "https://r2"}]}]
class H(http.server.BaseHTTPRequestHandler):
    def out(self, code, obj=None, hdr=None):
        b = b"" if obj is None else json.dumps(obj).encode()
        self.send_response(code)
        for k, v in (hdr or {}).items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def authed(self):
        return 'Token="jftok"' in (self.headers.get("Authorization") or "")
    def qb(self):
        return "QBT_SID_8080=qbsid" in (self.headers.get("Cookie") or "")
    def body(self):
        return self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
    def handle_any(self, m):
        u = urllib.parse.urlparse(self.path); p = u.path; b = self.body() if m in ("POST", "DELETE") else ""
        log.write(f"{m} {self.path} {b}\n"); log.flush()
        if p == "/System/Info/Public": return self.out(200, {"Id": "srv"})
        if p == "/Users/AuthenticateByName":
            return self.out(200, {"AccessToken": "jftok"}) if json.loads(b) == {"Username": "jfadmin", "Pw": "jfpw"} else self.out(401, {})
        if p == "/api/v2/app/version": return self.out(403, None)
        if p == "/api/v2/auth/login":
            f = urllib.parse.parse_qs(b)
            return self.out(204, None, {"Set-Cookie": "QBT_SID_8080=qbsid; HttpOnly; path=/"}) if f.get("username") == ["qb"] and f.get("password") == ["qbpw"] else self.out(200, "Fails.")
        if p.startswith("/api/v2/"):
            if not self.qb(): return self.out(403, None)
            f = urllib.parse.parse_qs(b)
            if p == "/api/v2/search/plugins": return self.out(200, S["qb"])
            if p == "/api/v2/search/installPlugin":
                S["qb"].append({"name": "new", "fullName": "New", "version": "1", "enabled": True, "url": f["sources"][0]}); return self.out(200, None)
            if p == "/api/v2/search/uninstallPlugin":
                S["qb"] = [x for x in S["qb"] if x["name"] not in f["names"]]; return self.out(200, None)
            if p == "/api/v2/search/enablePlugin":
                for x in S["qb"]:
                    if x["name"] in f["names"]: x["enabled"] = f["enable"] == ["true"]
                return self.out(200, None)
            return self.out(404, None)
        if not self.authed(): return self.out(401, {})
        if p == "/Plugins" and m == "GET": return self.out(200, S["plugins"])
        if p == "/Packages": return self.out(200, PKGS)
        if p == "/Repositories": return self.out(200, [{"Name": "Stable", "Url": "https://repo", "Enabled": True}])
        mm = re.fullmatch(r"/Packages/Installed/(.+)", p)
        if mm and m == "POST":
            q = urllib.parse.parse_qs(u.query)
            S["plugins"].append({"Name": urllib.parse.unquote(mm.group(1)), "Version": q["version"][0], "Id": q["assemblyGuid"][0], "Status": "Restart", "CanUninstall": True})
            return self.out(204, None)
        mm = re.fullmatch(r"/Plugins/(\w+)/([\d.]+)(?:/(Enable|Disable))?", p)
        if mm:
            pl = [x for x in S["plugins"] if x["Id"] == mm.group(1)]
            if not pl: return self.out(404, None)
            if m == "DELETE": pl[0]["Status"] = "Deleted"; return self.out(204, None)
            pl[0]["Status"] = "Active" if mm.group(3) == "Enable" else "Disabled"; return self.out(204, None)
        mm = re.fullmatch(r"/Plugins/(\w+)/Configuration", p)
        if mm:
            if m == "GET": return self.out(200, S["conf"].get(mm.group(1), {}))
            S["conf"][mm.group(1)] = json.loads(b); return self.out(204, None)
        if p == "/System/Configuration/branding":
            if m == "GET": return self.out(200, S.setdefault("brand", {"LoginDisclaimer": "Hello", "CustomCss": ".mine { color: red; }", "SplashscreenEnabled": False}))
            S["brand"] = json.loads(b); return self.out(204, None)
        if p == "/System/Restart":
            for x in S["plugins"]:
                if x["Status"] == "Restart": x["Status"] = "Active"
            S["plugins"] = [x for x in S["plugins"] if x["Status"] != "Deleted"]
            return self.out(204, None)
        return self.out(404, {})
    def do_GET(self): self.handle_any("GET")
    def do_POST(self): self.handle_any("POST")
    def do_DELETE(self): self.handle_any("DELETE")
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOS
"$PY" "$T/fake.py" "$FP" "$T/http.log" & FK=$!

# ---- fake docker (navidrome CLI, nextcloud occ) and cscli
cat >"$T/bin/docker" <<EOS
#!$(command -v "$PY")
import json, os, sys
T = "$T"; a = sys.argv[1:]
open(T + "/docker.log", "a").write(" ".join(a) + "\n")
st = T + "/nd/state.json"
S = json.load(open(st)) if os.path.exists(st) else {}
def save(): json.dump(S, open(st, "w"))
if a[0] == "ps":
    f = " ".join(a)
    print("ndc" if "service=navidrome" in f else ("nc" if "name=^nextcloud$" in f else "")); sys.exit(0)
if a[0] == "inspect": print(T + "/nd"); sys.exit(0)
if a[0] == "restart": sys.exit(0)
if a[0] == "exec" and "/app/navidrome" in a:
    c = a[a.index("plugin") + 1:]
    if c[0] == "list": print(json.dumps([{"ID": k, "Name": k, "Version": "1.0", "Enabled": v["enabled"], "Last Error": ""} for k, v in S.items()]))
    elif c[0] == "rescan":
        for f in os.listdir(T + "/nd/plugins"):
            S.setdefault(f[:-4], {"enabled": False, "config": {}})
        for k in list(S):
            if not os.path.exists(f"{T}/nd/plugins/{k}.ndp"): del S[k]
        save()
    elif c[0] == "info":
        if c[1].endswith(".ndp"):
            path = T + "/nd" + c[1][len("/data"):]
            if b"bad" in open(path, "rb").read(): print("not a plugin", file=sys.stderr); sys.exit(1)
            print("Name:    lyrics\nVersion: 2.0\nAuthor:  someone\nPermissions: http\nSHA256: x")
        elif c[1] in S: print(f"Name: {c[1]}\nVersion: 1.0\nConfig: {json.dumps(S[c[1]]['config'])}")
        else: print("not found", file=sys.stderr); sys.exit(1)
    elif c[0] in ("enable", "disable"):
        if c[1] not in S: print("no such plugin", file=sys.stderr); sys.exit(1)
        S[c[1]]["enabled"] = c[0] == "enable"; save()
    elif c[0] == "edit":
        if "--config-file" in c: S[c[1]]["config"] = json.loads(sys.stdin.read())
        S[c[1]]["flags"] = [x for x in c[2:] if x.startswith("--") and x != "--config-file"]; save()
    sys.exit(0)
if a[0] == "exec" and "occ" in a:
    o = a[a.index("occ") + 1:]; nc = T + "/nc.json"
    N = json.load(open(nc)) if os.path.exists(nc) else {"enabled": {"files": "2.0"}, "disabled": {}, "config": {}}
    if o[0] == "app:list": print(json.dumps({"enabled": N["enabled"], "disabled": N["disabled"]}))
    elif o[0] == "app:install": N["enabled"][o[1]] = "1.0"
    elif o[0] == "app:remove": N["enabled"].pop(o[1], None); N["disabled"].pop(o[1], None)
    elif o[0] == "app:disable": N["disabled"][o[1]] = N["enabled"].pop(o[1])
    elif o[0] == "app:enable": N["enabled"][o[1]] = N["disabled"].pop(o[1], "1.0")
    elif o[0] == "config:list": print(json.dumps({"apps": {o[1]: N["config"].get(o[1], {})}}))
    elif o[0] == "config:app:set": N["config"].setdefault(o[1], {})[o[2]] = o[3].split("=", 1)[1]
    json.dump(N, open(nc, "w")); sys.exit(0)
sys.exit(1)
EOS
cat >"$T/bin/cscli" <<EOS
#!$(command -v "$PY")
import json, os, sys
T = "$T"; a = sys.argv[1:]; st = T + "/cs.json"
S = json.load(open(st)) if os.path.exists(st) else {"collections": {"crowdsecurity/sshd": True, "crowdsecurity/nginx": False}}
if a[:2] == ["hub", "list"]:
    print(json.dumps({"collections": [{"name": n, "status": "enabled" if on else "disabled,update-available", "local_version": "0.1" if on else None, "description": "d"} for n, on in S["collections"].items()]}))
elif a[0] == "collections" and a[1] in ("install", "remove"):
    S["collections"][a[2]] = a[1] == "install"; json.dump(S, open(st, "w"))
else: sys.exit(1)
EOS
printf '#!/bin/sh\necho "systemctl $*" >>"%s/systemctl.log"\n' "$T" >"$T/bin/systemctl"
chmod +x "$T/bin/"*
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$FP/System/Info/Public" >/dev/null 2>&1 && break; sleep 0.1; done
export SF_DOCKER="$T/bin/docker" SF_CSCLI="$T/bin/cscli" SF_SYSTEMCTL="$T/bin/systemctl" SF_JF_URL="http://127.0.0.1:$FP" SF_QBIT_URL="http://127.0.0.1:$FP" \
       SF_MEDIA_ETC="$T/media" SF_PLUGINS_ETC="$T/etc/plugins"
sp() { "$PY" "$HERE/plugins/sf-plugins" "$@"; }

echo "== services"
sp services >"$T/s.json"
[[ "$(jq -r '[.[] | select(.available) | .service] | join(" ")' "$T/s.json")" == "jellyfin navidrome nextcloud crowdsec qbittorrent" ]] && ok "all five found (fakes)" || bad "services: $(cat "$T/s.json")"

echo "== jellyfin"
r="$(sp list jellyfin --catalog)"
[[ "$(jq -r '.installed[0].name + " " + (.catalog | map(.name + "=" + .version) | join(","))' <<<"$r")" == "AudioDB Fanart=15.0.0.0,Intro Skipper=1.2.0.0" ]] && ok "installed + catalog (newest version)" || bad "jf list: $r"
r="$(sp install jellyfin fanart --record)"
[[ "$(jq -r '.installed + " " + .version + " " + (.restart_needed|tostring)' <<<"$r")" == "Fanart 15.0.0.0 true" ]] && grep -q 'assemblyGuid=fff1&version=15.0.0.0' "$T/http.log" \
  && grep -qx fanart "$T/etc/plugins/jellyfin/plugins.list" && ok "install by name (any case): newest version, recorded, restart needed" || bad "jf install: $r"
[[ "$(sp list jellyfin | jq -r '[.restart_needed, (.installed[] | select(.name == "Fanart") | .kept)] | map(tostring) | join(" ")')" == "true true" ]] && ok "list: restart pending; Fanart kept by every run" || bad "jf kept"
sp restart jellyfin >/dev/null && [[ "$(sp list jellyfin | jq -r '.installed[] | select(.name=="Fanart") | .status')" == Active ]] && ok "restart: the plugin is active" || bad "jf restart"
r="$(echo '{"ApiKey":"k1"}' | sp config jellyfin AudioDB --set --record)"
[[ "$(jq -r .changed <<<"$r")" == true && "$(sp config jellyfin audiodb | jq -c .config)" == '{"ApiKey":"k1","Limit":5}' ]] && [[ "$(jq -c . "$T/etc/plugins/jellyfin/config/AudioDB.json")" == '{"ApiKey":"k1"}' ]] \
  && ok "settings: only the given keys change, and they are saved for every run" || bad "jf config: $r"
[[ "$(echo '{"ApiKey":"k1"}' | sp config jellyfin AudioDB --set | jq -r .changed)" == false ]] && ok "the same settings again: nothing changes" || bad "jf config idempotent"
sp disable jellyfin AudioDB >/dev/null && [[ "$(sp list jellyfin | jq -r '.installed[] | select(.name=="AudioDB") | .enabled')" == false ]] && ok "disable" || bad "jf disable"
set +e; sp remove jellyfin AudioDB >"$T/o" ; rc=$?; set -e
[[ $rc -eq 1 ]] && grep -q 'comes with Jellyfin' "$T/o" && ok "built-in plugins cannot be removed (says to disable)" || bad "jf remove builtin: $(cat "$T/o")"
sp remove jellyfin Fanart --record >/dev/null && ! grep -qi fanart "$T/etc/plugins/jellyfin/plugins.list" && ok "remove: gone from the records too" || bad "jf remove"
set +e; sp install jellyfin "No Such" >"$T/o"; rc=$?; set -e
[[ $rc -eq 1 && "$(jq -r .error "$T/o")" == *"not in Jellyfin's plugin catalog"* ]] && ok "unknown plugin: a plain error (JSON)" || bad "jf unknown"

echo "== jellyfin themes"
cat >"$T/brand.py" <<'EOS'
import json, sys, urllib.request
r = urllib.request.Request(sys.argv[1] + "/Users/AuthenticateByName", json.dumps({"Username": "jfadmin", "Pw": "jfpw"}).encode(), {"Authorization": "x"})
tok = json.load(urllib.request.urlopen(r))["AccessToken"]
print(json.load(urllib.request.urlopen(urllib.request.Request(sys.argv[1] + "/System/Configuration/branding", headers={"Authorization": f'x, Token="{tok}"'})))["CustomCss"])
EOS
css() { "$PY" "$T/brand.py" "http://127.0.0.1:$FP"; }
r="$(sp themes jellyfin)"
[[ "$(jq -r '[.current, .your_own_css, (.themes | map(.id) | join(","))] | map(tostring) | join(" ")' <<<"$r")" == "null true forge,elegantfin,finimalism" ]] \
  && [[ "$(jq -r '.themes[] | select(.id == "elegantfin") | .sha256 | length' <<<"$r")" == 64 ]] && ok "themes: the catalog (pinned), none applied, your own CSS seen" || bad "themes: $r"
r="$(sp theme jellyfin forge --record)"
c="$(css)"
[[ "$(jq -r .changed <<<"$r")" == true ]] && grep -q "^/\* serverforge theme: forge " <<<"$c" && grep -q -- "--sf-accent:#ff8a3d" <<<"$c" && [[ "$(tail -1 <<<"$c")" == ".mine { color: red; }" ]] \
  && grep -qx forge "$T/etc/plugins/jellyfin/theme" && ok "forge applied: its tokens in, your own CSS after it (so yours wins), kept for every run" || bad "apply forge: $r / $c"
[[ "$(sp theme jellyfin forge | jq -r .changed)" == false && "$(sp themes jellyfin | jq -r .current)" == forge ]] && ok "again: nothing changes; it says which theme is on" || bad "forge twice"
sp theme jellyfin none >/dev/null; [[ "$(css)" == ".mine { color: red; }" ]] && ok "none: the theme goes, your own CSS stays exactly" || bad "none: $(css)"
r="$(sp theme jellyfin https://x.example/t.css || true)"; [[ "$(jq -r .error <<<"$r")" == *"--sha256"* ]] && ok "a theme from an address needs its SHA-256" || bad "url without sha: $r"
r="$(sp theme jellyfin nosuch || true)"; [[ "$(jq -r .error <<<"$r")" == *"no theme"* ]] && ok "an unknown theme: refused, by name" || bad "unknown theme: $r"
cat >"$T/drop.py" <<'EOS'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("sfp", sys.argv[1]); spec = importlib.util.spec_from_loader("sfp", loader)
m = importlib.util.module_from_spec(spec); loader.exec_module(m)
css, dropped = m.drop_imports('@import url("https://cdn.example/x.css");\n@import url(https://fonts.googleapis.com/css2?family=Inter);\n.a{b:c}')
print(dropped, "fonts kept" if "@import url(https://fonts.googleapis.com" in css else "fonts gone", m.outside_of(css))
EOS
r="$("$PY" "$T/drop.py" "$HERE/plugins/sf-plugins")"
[[ "$r" == "['https://cdn.example/x.css'] fonts kept ['fonts.googleapis.com']" ]] && ok "imports of other style sheets are dropped (they could change); a font's stays and is listed as outside" || bad "drop_imports: $r"
sp apply >/dev/null; c="$(css)"; grep -q "serverforge theme: forge" <<<"$c" && ok "apply: the recorded theme comes back" || bad "apply theme: $c"

echo "== navidrome"
set +e; sp install navidrome https://example.org/x.ndp >"$T/o"; rc=$?; set -e
[[ $rc -eq 1 && "$(jq -r .error "$T/o")" == *"SHA-256"* ]] && ok "no SHA-256: refused" || bad "nd without sha: $(cat "$T/o")"
set +e; sp inspect navidrome http://example.org/x.ndp >"$T/o"; rc=$?; set -e
[[ $rc -eq 1 && "$(jq -r .error "$T/o")" == *"https://"* ]] && ok "plain http: refused" || bad "nd http"
mkdir -p "$T/nd/plugins-staging"; printf 'NDP-lyrics' >"$T/nd/plugins-staging/$(printf 'NDP-lyrics' | sha256sum | cut -d' ' -f1).ndp"
SHA="$(printf 'NDP-lyrics' | sha256sum | cut -d' ' -f1)"
r="$(sp install navidrome https://example.org/nd-lyrics.ndp --sha256 "$SHA" --record)"
[[ "$(jq -r '.installed + " " + .version' <<<"$r")" == "lyrics 2.0" && -f "$T/nd/plugins/lyrics.ndp" ]] && [[ "$(sp list navidrome | jq -r '.installed[0] | "\(.id) \(.enabled) \(.kept)"')" == "lyrics true true" ]] \
  && grep -qx "https://example.org/nd-lyrics.ndp $SHA lyrics" "$T/etc/plugins/navidrome/plugins.list" && ok "install (checked file): in plugins/, enabled, recorded with URL, SHA-256 and id" || bad "nd install: $r"
r="$(echo '{"config":{"source":"lrclib"},"allowed_hosts":"lrclib.net","all_libraries":true,"write_access":false}' | sp config navidrome lyrics --set)"
[[ "$(jq -c '.lyrics.config' "$T/nd/state.json")" == '{"source":"lrclib"}' && "$(jq -c '.lyrics.flags' "$T/nd/state.json")" == '["--allowed-hosts=lrclib.net","--all-libraries","--no-write-access"]' ]] \
  && ok "settings and permissions through 'plugin edit' (config on stdin)" || bad "nd config: $r $(cat "$T/nd/state.json")"
set +e; echo '{"evil":1}' | sp config navidrome lyrics --set >"$T/o"; rc=$?; set -e
[[ $rc -eq 1 ]] && ok "unknown Navidrome settings refused" || bad "nd unknown setting"
sp remove navidrome lyrics --record >/dev/null && [[ ! -f "$T/nd/plugins/lyrics.ndp" ]] && ! grep -q lyrics "$T/etc/plugins/navidrome/plugins.list" && ok "remove: file gone, record gone" || bad "nd remove"

echo "== nextcloud, crowdsec, qbittorrent"
sp install nextcloud bookmarks --record >/dev/null && [[ "$(sp list nextcloud | jq -r '[.installed[] | "\(.id):\(.kept)"] | join(" ")')" == "bookmarks:true files:false" ]] && ok "nextcloud: app installed and kept" || bad "nc install"
echo '{"defaultSort":"title"}' | sp config nextcloud bookmarks --set >/dev/null && [[ "$(sp config nextcloud bookmarks | jq -r .config.defaultSort)" == title ]] && ok "nextcloud: app settings" || bad "nc config"
set +e; sp install nextcloud 'Bad;id' >/dev/null; rc=$?; set -e; [[ $rc -eq 1 ]] && ok "nextcloud: bad app ids refused" || bad "nc bad id"
sp install crowdsec collections/crowdsecurity/nginx >/dev/null && [[ "$(sp list crowdsec | jq -r '[.installed[].id] | join(" ")')" == "collections/crowdsecurity/sshd collections/crowdsecurity/nginx" ]] && ok "crowdsec: hub collection installed" || bad "cs install"
set +e; sp install crowdsec nginx >/dev/null; rc=$?; set -e; [[ $rc -eq 1 ]] && ok "crowdsec: TYPE/AUTHOR/NAME required" || bad "cs bad id"
sp install qbittorrent https://example.org/new.py --record >/dev/null && [[ "$(sp list qbittorrent | jq -r '[.installed[].id] | join(" ")')" == "eztv new" ]] && ok "qbittorrent: search plugin installed (login with QBT_SID cookie, 204)" || bad "qb install"
sp disable qbittorrent eztv >/dev/null && [[ "$(sp list qbittorrent | jq -r '.installed[0].enabled')" == false ]] && ok "qbittorrent: disable" || bad "qb disable"
set +e; sp install qbittorrent https://example.org/x.sh >/dev/null; rc=$?; set -e; [[ $rc -eq 1 ]] && ok "qbittorrent: only .py over https" || bad "qb bad url"

echo "== apply: what the config and the records ask for"
sp remove nextcloud bookmarks >/dev/null          # gone by hand, still recorded
printf 'CROWDSEC_HUB="collections/crowdsecurity/caddy"\n' >"$T/c.env"
mkdir -p "$T/etc/plugins/jellyfin/config"; echo '{"Limit": 9}' >"$T/etc/plugins/jellyfin/config/AudioDB.json"
r="$(sp apply --config "$T/c.env")"
[[ "$(jq -c '[.nextcloud.installed, .crowdsec.installed, .jellyfin.configured, .ok]' <<<"$r")" == '[["bookmarks"],["collections/crowdsecurity/caddy"],["AudioDB"],true]' ]] \
  && grep -qx "systemctl reload crowdsec" "$T/systemctl.log" && ok "apply: recorded app back, config's hub item (CrowdSec reloaded), saved settings; nothing removed" || bad "apply: $r"
r="$(sp apply --config "$T/c.env")"
[[ "$(jq -c '[.nextcloud.installed, .crowdsec.installed, .jellyfin.configured]' <<<"$r")" == '[[],[],[]]' ]] && ok "apply again: nothing to do" || bad "apply twice: $r"

for kv in "JELLYFIN_PLUGINS:modules/medialink.sh" "CLOUD_APPS:modules/cloud.sh"; do
  k="${kv%%:*}"; d="$(sed -n "s/^ *cfg $k \"\(.*\)\"$/\1/p" "$HERE/${kv#*:}")"
  grep -qF "conf.get(\"$k\", \"$d\")" "$HERE/plugins/sf-plugins" || bad "sf-plugins' default for $k is not the module's ($d)"
done; ok "the module defaults sf-plugins assumes are the modules' own"
echo "== the module"
run_mod() (
  set -Eeuo pipefail
  export DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=plugins PLUGINS_ROOT="$T/root" PLUGINS_PY="$PY" SF_BACKUP_D="$T/backup.d"
  unset SF_PLUGINS_ETC
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"
  # shellcheck disable=SC1091
  . "$HERE/modules/plugins.sh"
  module_plugins
)
set +e; run_mod CROWDSEC_HUB="collections/crowdsecurity/traefik" >"$T/m1.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] && grep -q 'crowdsec: collections/crowdsecurity/traefik installed' "$T/m1.log" && [[ -x "$T/root/usr/local/sbin/sf-plugins" && -f "$T/root/etc/serverforge/plugins/README" ]] \
  && grep -qx "$T/root/etc/serverforge/plugins" "$T/backup.d/plugins.paths" && ok "module: installs sf-plugins, applies, backs up your files" || { bad "module rc=$rc"; tail -5 "$T/m1.log"; }
for v in 'NAVIDROME_PLUGINS=https://x/a.ndp' 'NAVIDROME_PLUGINS=http://x/a.ndp#sha256=0000000000000000000000000000000000000000000000000000000000000000' 'QBIT_SEARCH_PLUGINS=https://x/a.sh' 'CROWDSEC_HUB=nginx'; do
  set +e; run_mod "$v" >/dev/null 2>&1; rc=$?; set -e
  [[ $rc -ne 0 ]] || bad "module accepted $v"
done; ok "module: plugin lists checked (Navidrome needs https and a SHA-256)"
mkdir -p "$T/root/etc/serverforge/plugins/jellyfin"; echo "Nope Plugin" >"$T/root/etc/serverforge/plugins/jellyfin/plugins.list"
set +e; run_mod >"$T/m2.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "plugins: jellyfin: Nope Plugin: 'Nope Plugin' is not in" "$T/m2.log" && ok "module: a plugin that cannot be installed fails the module, by name" || { bad "module failure: rc=$rc"; tail -3 "$T/m2.log"; }
[[ $fail -eq 0 ]] && echo "PLUGINS TESTS PASSED" || { echo "PLUGINS TESTS FAILED"; exit 1; }
