#!/usr/bin/env bash
# mcp/serverforge-mcp over stdio: the MCP handshake and tools, and the rule it enforces: apply only
# with a token from a dry run of the same config contents and modules, once, within its lifetime.
# A stub setup.sh records the runs (nothing is changed); one dry run goes through the real setup.sh.
set -Eeuo pipefail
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
  *" --status "*) echo '{"serverforge":"x","health":{"ok":true}}' ;;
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
[[ "$(jq -r 'select(.id == 2) | [.result.tools[].name] | sort | join(",")' <<<"$out")" == "apply,drift,dry_run,list_modules,pending_steps,status" ]] && ok "six tools" || bad "tools: $out"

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
[[ $fail -eq 0 ]] && echo "MCP TESTS PASSED" || { echo "MCP TESTS FAILED"; exit 1; }
