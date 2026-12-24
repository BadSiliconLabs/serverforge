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
[[ $fail -eq 0 ]] && echo "CFTUNNEL TESTS PASSED" || { echo "CFTUNNEL TESTS FAILED"; exit 1; }
