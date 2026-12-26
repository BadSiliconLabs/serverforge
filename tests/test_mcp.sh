#!/usr/bin/env bash
# mcp/serverforge-mcp over stdio: the MCP handshake and tools, and the rule it enforces: apply only
# with a token from a dry run of the same config contents and modules, once, within its lifetime.
# A stub setup.sh records the runs (nothing is changed); one dry run goes through the real setup.sh.
set -Eeuo pipefail
PY="${SF_TEST_PY:-python3}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
cat >"$T/setup.sh" <<EOS
#!/usr/bin/env bash
echo "\$*" >>"$T/runs.log"
case " \$* " in
  *" --list "*) echo '{"serverforge":"x","modules":[{"name":"base"}]}' ;;
  *" --status "*) echo '{"serverforge":"x","health":{"ok":true},"containers":[{"name":"media-sonarr-1","image":"lscr.io/x/sonarr:latest","version":"4","status":"Up","update_ready":true},{"name":"media-radarr-1","image":"r","version":"5","status":"Up","update_ready":false}]}' ;;
  *" -n "*) m="base"; [[ "\$*" == *"-m docker"* ]] && m="docker"; echo "{\"ok\":true,\"dry_run\":true,\"plan\":[\"\$m\"]}" ;;
  *" -y "*) echo '{"ok":true,"dry_run":false,"plan":["base"]}' ;;
esac
EOS
chmod +x "$T/setup.sh"
printf 'MODULES="base"\n' >"$T/config.env"
# mcp REQUEST... : one server process, these JSON-RPC requests in order, the answers (one per line)
mcp() { printf '%s\n' "$@" | SF_MCP_SETUP="${SETUP:-$T/setup.sh}" SF_MCP_TOKEN_TTL="${TTL:-1800}" python3 "$HERE/mcp/serverforge-mcp"; }
call() { printf '{"jsonrpc":"2.0","id":%s,"method":"tools/call","params":{"name":"%s","arguments":%s}}' "$1" "$2" "$3"; }
text() { jq -r "select(.id == $1) | .result.content[0].text" <<<"$2"; }
iserr() { jq -r "select(.id == $1) | .result.isError" <<<"$2"; }

out="$(mcp '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}' '{"jsonrpc":"2.0","method":"notifications/initialized"}' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')"
[[ "$(jq -r 'select(.id == 1) | .result.serverInfo.name' <<<"$out")" == serverforge && "$(jq -r 'select(.id == 1) | .result.capabilities | has("tools")' <<<"$out")" == true ]] && ok "initialize: server info, tools capability" || bad "initialize: $out"
[[ "$(wc -l <<<"$out")" -eq 2 ]] && ok "no answer to the notification" || bad "answered a notification"
[[ "$(jq -r 'select(.id == 2) | [.result.tools[].name] | sort | join(",")' <<<"$out")" == "addon_panel,addon_preview,addon_read,addon_run,addons_list,app_update,app_update_preview,app_updates,apply,audit,backups,drift,dry_run,history,jellyfin_themes,list_modules,media_franchise,media_import,media_know,media_related,media_search,media_set_status,media_titles,media_want,media_want_many,pending_steps,people,plugins_change,plugins_inspect,plugins_list,plugins_preview,status,templates" ]] && ok "seven setup tools (templates too), nine for the media catalog, five for plugins and themes, five for add-ons, three for updates, four from the gateway" || bad "tools: $out"

C="$T/config.env"
out="$(mcp "$(call 3 apply "{\"config\":\"$C\",\"approval_token\":\"made-up\"}")")"
[[ "$(iserr 3 "$out")" == true ]] && grep -q "run dry_run first" <<<"$(text 3 "$out")" && ! grep -q -- ' -y' "$T/runs.log" 2>/dev/null && ok "apply without a dry run: refused, nothing run" || bad "apply without token: $out"

: >"$T/runs.log"
out="$(mcp "$(call 4 dry_run "{\"config\":\"$C\"}")")"
tok="$(text 4 "$out" | jq -r .approval_token)"
[[ ${#tok} -eq 32 ]] && grep -q "Show the user the plan" <<<"$(text 4 "$out")" && ok "dry_run: the plan, an approval token, and what to do next" || bad "dry_run: $out"
# a token lives in one server process: dry run and apply in the same session
session() { # dry_run then the given calls, in one process; prints all answers
  local first; first="$(call 10 dry_run "{\"config\":\"$C\"${MODS:+,\"modules\":$MODS}}")"
  { echo "$first"; sleep 0.3; for c in "$@"; do echo "$c"; done; } | SF_MCP_SETUP="$T/setup.sh" SF_MCP_TOKEN_TTL="${TTL:-1800}" python3 -c '
import json, subprocess, sys, os, re
p = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
lines = sys.stdin.read().splitlines()
def send(l): p.stdin.write(l + "\n"); p.stdin.flush(); a = p.stdout.readline(); print(a.strip()); return a
tok = json.loads(json.loads(send(lines[0]))["result"]["content"][0]["text"])["approval_token"]
pre = os.environ.get("BEFORE_APPLY")
for l in lines[1:]:
    if pre: subprocess.run(pre, shell=True); pre = None
    if l.startswith("SLEEP"): import time; time.sleep(float(l.split()[1])); continue
    send(l.replace("TOKEN", tok))
p.stdin.close(); p.wait()' "$HERE/mcp/serverforge-mcp"
}
: >"$T/runs.log"
out="$(session "$(call 11 apply "{\"config\":\"$C\",\"approval_token\":\"TOKEN\"}")" "$(call 12 apply "{\"config\":\"$C\",\"approval_token\":\"TOKEN\"}")")"
[[ "$(iserr 11 "$out")" == false ]] && grep -q -- "-c $C -y" "$T/runs.log" && ok "apply with the dry run's token: runs (-y)" || bad "apply with token: $out"
[[ "$(iserr 12 "$out")" == true && "$(grep -c -- ' -y' "$T/runs.log")" == 1 ]] && ok "the same token a second time: refused" || bad "token reused"
: >"$T/runs.log"
out="$(BEFORE_APPLY="echo 'SSH_PORT=2222' >>$C" session "$(call 13 apply "{\"config\":\"$C\",\"approval_token\":\"TOKEN\"}")")"
[[ "$(iserr 13 "$out")" == true ]] && grep -q "changed since the dry run" <<<"$(text 13 "$out")" && ! grep -q -- ' -y' "$T/runs.log" && ok "config edited after the dry run: refused" || bad "edited config applied: $out"
out="$(session "$(call 14 apply "{\"config\":\"$C\",\"modules\":[\"docker\"],\"approval_token\":\"TOKEN\"}")")"
[[ "$(iserr 14 "$out")" == true ]] && ok "other modules than the dry run's: refused" || bad "module switch applied"
out="$(TTL=1 session "SLEEP 2" "$(call 15 apply "{\"config\":\"$C\",\"approval_token\":\"TOKEN\"}")")"
[[ "$(iserr 15 "$out")" == true ]] && grep -q "expired" <<<"$(text 15 "$out")" && ok "an expired token: refused" || bad "expired token: $out"
out="$(mcp "$(call 16 dry_run '{"config":"config.env"}')")"
grep -q "absolute path" <<<"$(text 16 "$out")" && ok "a relative config path: refused" || bad "relative path"

echo "== through the real setup.sh"
printf 'MODULES="base,anvil"\n' >"$T/real.env"
out="$(SETUP="$HERE/setup.sh" mcp "$(call 20 dry_run "{\"config\":\"$T/real.env\"}")" "$(call 21 list_modules '{}')")"
jq -e '.ok and .dry_run and .plan == ["base","anvil"] and (.approval_token | length) == 32' <<<"$(text 20 "$out")" >/dev/null && ok "real dry run through MCP: plan + token" || bad "real dry run: $(text 20 "$out" | head -c 300)"
[[ "$(text 21 "$out" | jq '.modules | length')" -ge 20 ]] && ok "real list_modules" || bad "real list"
echo "== the media catalog tools (against a fake medialib)"
MLP="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
python3 - "$MLP" "$T/ml.log" <<'PY' &
import http.server, json, sys
log = open(sys.argv[2], "a")
class H(http.server.BaseHTTPRequestHandler):
    def reply(self, obj, code=200):
        b = json.dumps(obj).encode(); self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        log.write("GET " + self.path + "\n"); log.flush()
        self.reply({"name": "MCU", "items": [{"title": "Iron Man", "status": "have"}]})
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        log.write("POST " + self.path + " " + body + "\n"); log.flush()
        if self.path == "/api/titles/999": return self.reply({"error": "no such entry"}, 400)
        self.reply({"wanted": {"id": 7}}, 201)
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
MLPID=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$MLP/x" >/dev/null 2>&1 && break; sleep 0.1; done
out="$(SF_MCP_MEDIALIB_URL="http://127.0.0.1:$MLP" mcp "$(call 40 media_franchise '{"name":"MCU"}')" "$(call 41 media_want_many '{"items":[{"kind":"movie","tmdb":"10138","title":"Iron Man 2"}]}')" \
  "$(call 42 media_know '{"query":"Dune","year":1984}')" "$(call 43 media_search '{"query":"Dune","where":"library"}')" "$(call 44 media_set_status '{"entry":999,"status":"wanted"}')")"
grep -q '^GET /api/franchise?q=MCU$' "$T/ml.log" && [[ "$(iserr 40 "$out")" == false ]] && grep -q "Iron Man" <<<"$(text 40 "$out")" && ok "media_franchise asks medialib" || bad "franchise: $out $(cat "$T/ml.log")"
grep -q '^POST /api/franchise {"items": \[{"kind": "movie", "tmdb": "10138"' "$T/ml.log" && ok "media_want_many posts the picked ids" || bad "want_many: $(cat "$T/ml.log")"
grep -q '^POST /api/titles .*"status": "known"' "$T/ml.log" && ok "media_know: recorded as known, not downloaded" || bad "know: $(cat "$T/ml.log")"
grep -q '^GET /api/items?q=Dune&kind=movie' "$T/ml.log" && ok "media_search where=library: your files" || bad "library search: $(cat "$T/ml.log")"
[[ "$(iserr 44 "$out")" == true ]] && grep -q "no such entry" <<<"$(text 44 "$out")" && ok "an error from medialib comes back as an error" || bad "error: $out"
kill "$MLPID" 2>/dev/null || true
out="$(SF_MCP_MEDIALIB_URL="http://127.0.0.1:1" mcp "$(call 45 media_titles '{}')")"
[[ "$(iserr 45 "$out")" == true ]] && grep -q "not answering" <<<"$(text 45 "$out")" && ok "medialib not running: says so" || bad "down: $out"

echo "== plugins"
cat >"$T/sfp" <<EOS
#!/bin/sh
{ printf '%s|' "\$@"; printf ' stdin=%s\n' "\$(cat)"; } >>"$T/sfp.log"
case "\$1 \$2 \$3 \$4" in
  *--set*) echo '{"plugin":"AudioDB","changed":true,"saved":true}'; exit 0 ;;
esac
case "\$1 \$2 \$3" in
  "services  ") echo '[{"service":"jellyfin","available":true}]' ;;
  "list jellyfin --catalog") echo '{"installed":[],"catalog":[{"id":"fff1","name":"Fanart","version":"15"}]}' ;;
  "config jellyfin AudioDB") echo '{"config":{"ApiKey":""},"saved":null}' ;;
  "inspect navidrome https://x/a.ndp") echo '{"name":"lyrics","author":"someone","permissions":"http","sha256":"ab"}' ;;
  "themes jellyfin ") echo '{"current":null,"themes":[{"id":"forge"},{"id":"elegantfin"}]}' ;;
  "theme jellyfin elegantfin") case "\$4" in --check) echo '{"id":"elegantfin","source":"https://raw.githubusercontent.com/x","sha256":"aa","outside_found":["fonts.googleapis.com"]}' ;; *) echo '{"theme":"elegantfin","changed":true}' ;; esac ;;
  *) echo '{"ok":true}' ;;
esac
EOS
chmod +x "$T/sfp"
pm() { SF_MCP_PLUGINS="$T/sfp" mcp "$@"; }
out="$(pm "$(call 50 plugins_list '{}')" "$(call 51 plugins_preview '{"service":"jellyfin","action":"install","id":"Fanart"}')")"
[[ "$(text 50 "$out" | jq -r '.services[0].service')" == jellyfin ]] && [[ "$(text 51 "$out" | jq -r '.plugin.name + " " + .command')" == "Fanart sf-plugins install jellyfin Fanart --record" ]] \
  && ! grep -q '^install|' "$T/sfp.log" && ok "plugins_preview: the catalog entry and the exact command; nothing installed" || bad "plugins preview: $out"
TOKP="$(text 51 "$out" | jq -r .approval_token)"
out="$(pm "$(call 52 plugins_change '{"service":"jellyfin","action":"install","id":"Fanart"}')" "$(call 53 plugins_preview '{"service":"jellyfin","action":"install","id":"Nope"}')" \
          "$(call 54 plugins_preview '{"service":"navidrome","action":"install","id":"https://x/a.ndp"}')")"
[[ "$(iserr 52 "$out")" == true && "$(iserr 53 "$out")" == true && "$(iserr 54 "$out")" == true ]] && ! grep -q '^install|' "$T/sfp.log" \
  && ok "no token: refused; not in the catalog: refused; Navidrome without its SHA-256: refused" || bad "plugins refusals: $out"
# a token from another server process (tokens live in the process) is worthless: one process for the whole flow
out="$(pm "$(call 55 plugins_preview '{"service":"jellyfin","action":"install","id":"Fanart"}')")"; T1="$(text 55 "$out" | jq -r .approval_token)"
[[ -n "$TOKP" && "$T1" != "$TOKP" ]] || bad "tokens repeat"
flow="$(pm "$(call 56 plugins_preview '{"service":"jellyfin","action":"config","id":"AudioDB","settings":{"ApiKey":"k1"}}')")"
[[ "$(text 56 "$flow" | jq -c '[.settings_now, .settings_new]')" == '[{"ApiKey":""},{"ApiKey":"k1"}]' ]] && ok "config preview: the settings now and the new ones" || bad "config preview: $flow"
# the whole flow in one process: preview, then the change with its token, then the token again
SF_MCP_PLUGINS="$T/sfp" python3 - "$HERE/mcp/serverforge-mcp" "$T" <<'EOP' >"$T/flow.out"
import json, subprocess, sys
p = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
def call(i, name, args):
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": name, "arguments": args}}) + "\n"); p.stdin.flush()
    return json.loads(json.loads(p.stdout.readline())["result"]["content"][0]["text"])
cfg = {"service": "jellyfin", "action": "config", "id": "AudioDB", "settings": {"ApiKey": "k1"}}
tok = call(1, "plugins_preview", cfg)["approval_token"]
other = call(2, "plugins_change", {**cfg, "settings": {"ApiKey": "evil"}, "approval_token": tok})
tok = call(3, "plugins_preview", cfg)["approval_token"]
good = call(4, "plugins_change", {**cfg, "approval_token": tok})
again = call(5, "plugins_change", {**cfg, "approval_token": tok})
print(json.dumps([other.get("ok"), good.get("changed"), again.get("ok")]))
EOP
[[ "$(cat "$T/flow.out")" == "[false, true, false]" ]] && ok "plugins_change: only the previewed change, once" || bad "plugins flow: $(cat "$T/flow.out")"
grep -qF 'config|jellyfin|AudioDB|--set|--record| stdin={"ApiKey": "k1"}' "$T/sfp.log" && ! grep -q evil "$T/sfp.log" && ok "settings on stdin, recorded for every run; the other settings never sent" || bad "plugins stdin: $(cat "$T/sfp.log")"

echo "== add-ons"
mkdir -p "$T/ship/game/actions" "$T/own"
printf '#!/usr/bin/env bash\n# game: a test add-on\nmodule_game() { :; }\n' >"$T/ship/game/module.sh"
cat >"$T/ship/game/addon.json" <<'EOS'
{"name": "game", "title": "Game", "panel": {"status": "status", "logs": "logs",
 "tabs": [{"title": "Players", "blocks": [{"type": "list", "source": "players", "item_actions": ["kick"]}]}],
 "actions": [{"id": "kick", "label": "Kick", "input": {"type": "text", "pattern": "^[a-z]{3,16}$"}, "confirm": "They are disconnected."},
             {"id": "weather", "label": "Weather", "input": {"type": "choice", "options": ["clear", "rain"]}}]}}
EOS
printf '#!/bin/sh\necho "{\\"state\\": \\"running\\", \\"summary\\": \\"2 online\\"}"\n' >"$T/ship/game/actions/status"
printf '#!/bin/sh\necho "{\\"items\\": [{\\"id\\": \\"alice\\"}]}"\n' >"$T/ship/game/actions/players"
printf '#!/bin/sh\necho "kicked $SF_INPUT" | tee -a "%s/kicks"\n' "$T" >"$T/ship/game/actions/kick"
printf '#!/bin/sh\necho "$SF_INPUT"\n' >"$T/ship/game/actions/weather"
printf '#!/bin/sh\necho secret\n' >"$T/ship/game/actions/hidden"
chmod 755 "$T/ship/game/actions/"*
printf 'MODULES="base,game"\n' >"$T/addon-cfg.env"
am() { SF_MCP_ADDONS_SHIPPED="$T/ship" SF_MCP_ADDONS_OWN="$T/own" mcp "$@"; }
out="$(am "$(call 60 addons_list "{\"config\":\"$T/addon-cfg.env\"}")" "$(call 61 addon_panel "{\"name\":\"game\",\"config\":\"$T/addon-cfg.env\"}")" \
          "$(call 62 addon_read '{"name":"game","source":"players"}')" "$(call 63 addon_read '{"name":"game","source":"hidden"}')")"
[[ "$(text 60 "$out" | jq -c '.addons')" == '[{"name":"game","title":"Game","description":"","installed":true,"own":false}]' ]] && ok "addons_list: the add-ons, turned on or not" || bad "addons_list: $out"
text 61 "$out" | jq -e '.status.summary == "2 online" and (.read_only == ["logs", "players", "status"]) and ([.actions[].id] == ["kick", "weather"])' >/dev/null \
  && ok "addon_panel: its actions, its read-only ones, its status" || bad "addon_panel: $(text 61 "$out")"
[[ "$(text 62 "$out" | jq -r '.output.items[0].id')" == alice && "$(text 63 "$out" | jq -r .ok)" == false ]] && ok "addon_read: read-only actions only" || bad "addon_read"
SF_MCP_ADDONS_SHIPPED="$T/ship" SF_MCP_ADDONS_OWN="$T/own" python3 - "$HERE/mcp/serverforge-mcp" "$T" <<'EOP' >"$T/aflow.out"
import json, subprocess, sys
p = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
def call(i, name, args):
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": name, "arguments": args}}) + "\n"); p.stdin.flush()
    return json.loads(json.loads(p.stdout.readline())["result"]["content"][0]["text"])
cfg = sys.argv[2] + "/addon-cfg.env"
bad_input = call(1, "addon_preview", {"name": "game", "action": "kick", "input": "Alice; rm"})
bad_choice = call(2, "addon_preview", {"name": "game", "action": "weather", "input": "snow"})
no_token = call(3, "addon_run", {"name": "game", "action": "kick", "input": "alice", "config": cfg})
pv = call(4, "addon_preview", {"name": "game", "action": "kick", "input": "alice"})
other = call(5, "addon_run", {"name": "game", "action": "kick", "input": "bob", "config": cfg, "approval_token": pv["approval_token"]})
pv = call(6, "addon_preview", {"name": "game", "action": "kick", "input": "alice"})
good = call(7, "addon_run", {"name": "game", "action": "kick", "input": "alice", "config": cfg, "approval_token": pv["approval_token"]})
again = call(8, "addon_run", {"name": "game", "action": "kick", "input": "alice", "config": cfg, "approval_token": pv["approval_token"]})
print(json.dumps([bad_input["ok"], bad_choice["ok"], no_token["ok"], pv["warning"], other["ok"], good.get("output"), again["ok"]]))
EOP
[[ "$(cat "$T/aflow.out")" == '[false, false, false, "They are disconnected.", false, "kicked alice\n", false]' && "$(cat "$T/kicks")" == "kicked alice" ]] \
  && ok "addon_run: input checked, its warning shown, only the previewed action, once" || bad "addon flow: $(cat "$T/aflow.out")"


echo "== templates"
out="$(SETUP="$HERE/setup.sh" mcp "$(call 70 templates '{}')" "$(call 71 templates '{"name":"minimal"}')" "$(call 72 templates '{"name":"nope"}')")"
[[ "$(text 70 "$out" | jq -r '.templates | map(.name) | index("home-media") != null')" == true && "$(text 71 "$out" | jq -r .config)" == "$(cat "$HERE/templates/minimal.env")" && "$(iserr 72 "$out")" == true ]] \
  && ok "templates: the list (from setup.sh), one config's text, an unknown name refused" || bad "templates: $out"

echo "== jellyfin themes"
out="$(pm "$(call 80 jellyfin_themes '{}')" "$(call 81 plugins_preview '{"service":"jellyfin","action":"theme","id":"elegantfin"}')" "$(call 82 plugins_preview '{"service":"navidrome","action":"theme","id":"forge"}')")"
[[ "$(text 80 "$out" | jq -r '.themes | map(.id) | join(",")')" == "forge,elegantfin" ]] && [[ "$(text 81 "$out" | jq -r '.theme.outside_found[0] + " " + .command')" == "fonts.googleapis.com sf-plugins theme jellyfin elegantfin --record" ]] \
  && [[ "$(iserr 82 "$out")" == true ]] && ! grep -q '^theme|jellyfin|elegantfin|--record' "$T/sfp.log" && ok "themes: the list; a preview shows where the theme comes from and what it loads, applies nothing; Jellyfin only" || bad "themes: $out"
"$PY" - "$HERE/mcp/serverforge-mcp" "$T" <<'EOS' >"$T/tflow.out"
import json, os, subprocess, sys
env = dict(os.environ, SF_MCP_SETUP=sys.argv[2] + "/setup.sh", SF_MCP_PLUGINS=sys.argv[2] + "/sfp")
p = subprocess.Popen([sys.executable, sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env)
def call(i, name, args):
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": name, "arguments": args}}) + "\n"); p.stdin.flush()
    return json.loads(json.loads(p.stdout.readline())["result"]["content"][0]["text"])
a = {"service": "jellyfin", "action": "theme", "id": "elegantfin"}
tok = call(1, "plugins_preview", a)["approval_token"]
other = call(2, "plugins_change", {**a, "id": "none", "approval_token": tok})
tok = call(3, "plugins_preview", a)["approval_token"]
good = call(4, "plugins_change", {**a, "approval_token": tok})
print(json.dumps([other.get("ok"), good.get("changed")]))
EOS
[[ "$(cat "$T/tflow.out")" == "[false, true]" ]] && grep -q '^theme|jellyfin|elegantfin|--record|' "$T/sfp.log" && ! grep -q '^theme|jellyfin|none' "$T/sfp.log" \
  && ok "plugins_change action=theme: only the previewed theme, with its token, recorded" || bad "theme change: $(cat "$T/tflow.out") $(tail -2 "$T/sfp.log")"

echo "== the apps' updates"
printf '#!/bin/sh\necho "$*" >>"%s/upd.log"\necho "{\\"name\\":\\"$2\\",\\"result\\":\\"rolled_back\\",\\"message\\":\\"$2 did not come up\\",\\"log\\":[\\"boom\\"]}"\nexit 6\n' "$T" >"$T/appupd"; chmod +x "$T/appupd"
um() { SF_MCP_APP_UPDATE="$T/appupd" mcp "$@"; }
out="$(um "$(call 90 app_updates '{}')" "$(call 91 app_update_preview '{"name":"media-radarr-1"}')" "$(call 92 app_update '{"name":"media-sonarr-1","approval_token":"x"}')")"
[[ "$(text 90 "$out" | jq -r '.updatable | map(.name) | join(",")')" == media-sonarr-1 && "$(iserr 91 "$out")" == true && "$(iserr 92 "$out")" == true ]] && [[ ! -s "$T/upd.log" ]] \
  && ok "app_updates: only the ones with a newer image; nothing updated without a preview's token" || bad "updates: $out"
"$PY" - "$HERE/mcp/serverforge-mcp" "$T" <<'EOS' >"$T/uflow.out"
import json, os, subprocess, sys
env = dict(os.environ, SF_MCP_SETUP=sys.argv[2] + "/setup.sh", SF_MCP_APP_UPDATE=sys.argv[2] + "/appupd")
p = subprocess.Popen([sys.executable, sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env)
def call(i, name, args):
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": name, "arguments": args}}) + "\n"); p.stdin.flush()
    return json.loads(json.loads(p.stdout.readline())["result"]["content"][0]["text"])
tok = call(1, "app_update_preview", {"name": "media-sonarr-1"})["approval_token"]
wrong = call(2, "app_update", {"name": "media-radarr-1", "approval_token": tok})
tok = call(3, "app_update_preview", {"name": "media-sonarr-1"})["approval_token"]
r = call(4, "app_update", {"name": "media-sonarr-1", "approval_token": tok})
again = call(5, "app_update", {"name": "media-sonarr-1", "approval_token": tok})
print(json.dumps([wrong["ok"], r["ok"], r["result"], r["log"], again["ok"]]))
EOS
[[ "$(cat "$T/uflow.out")" == '[false, false, "rolled_back", ["boom"], false]' && "$(cat "$T/upd.log")" == "--json media-sonarr-1" ]] \
  && ok "app_update: only the previewed app, once; a rollback comes back as it is (with the log)" || bad "update flow: $(cat "$T/uflow.out")"

echo "== the gateway (read only)"
cat >"$T/gw" <<'EOS'
#!/bin/sh
case "$1" in backups) echo '{"kind":"local","offsite":false}' ;; history) echo "{\"hours\":$2,\"points\":[]}" ;; user) echo '[{"name":"admin","role":"admin","devices":[]}]' ;; audit) echo '[{"action":"login"}]' ;; esac
EOS
chmod +x "$T/gw"
out="$(SF_MCP_GATEWAY="$T/gw" mcp "$(call 95 history '{"hours":6}')" "$(call 96 people '{}')" "$(call 97 audit '{"n":5}')" "$(call 99 backups '{}')")"
[[ "$(text 95 "$out" | jq -r .result.hours) $(text 96 "$out" | jq -r '.result[0].name') $(text 97 "$out" | jq -r '.result[0].action') $(text 99 "$out" | jq -r .result.offsite)" == "6 admin login false" ]] && ok "history, people, audit, backups: from sf-gateway" || bad "gateway tools: $out"
out="$(SF_MCP_GATEWAY="$T/nope" mcp "$(call 98 people '{}')")"; [[ "$(iserr 98 "$out")" == true ]] && grep -q "not installed" < <(text 98 "$out") && ok "no gateway: said so" || bad "no gateway: $out"
[[ $fail -eq 0 ]] && echo "MCP TESTS PASSED" || { echo "MCP TESTS FAILED"; exit 1; }
