#!/usr/bin/env bash
# setup.sh --remove MODULE, in a scratch tree: from the manifest (what the module wrote), units stopped
# (timers first), compose projects brought down, files deleted after a backup, Caddy reloaded; data and
# other modules' files kept; refused for the modules that hold the machine together; a dry run changes nothing.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mkdir -p "$T/bin" "$T/state/steps" "$T/sys/systemd/system" "$T/apps" "$T/caddy/conf.d" "$T/data"
for c in systemctl docker caddy; do printf '#!/bin/sh\necho "%s $*" >>"%s/calls.log"\n' "$c" "$T" >"$T/bin/$c"; done
chmod +x "$T/bin/"*
mk() { printf '%s\n' "$2" >"$1"; printf '%s\t%s\t%s\tr1\n' "$1" "$(sha256sum <"$1" | cut -d' ' -f1)" "$3" >>"$T/state/managed.tsv"; }
mk "$T/apps/compose.yaml" "name: apps" apps
mk "$T/sys/systemd/system/sf-apps.service" "[Service]" apps
mk "$T/sys/systemd/system/sf-apps.timer" "[Timer]" apps
mk "$T/caddy/conf.d/apps.caddy" "x {}" apps
mk "$T/sys/systemd/system/sf-ddns.service" "[Service]" ddns
echo "my vault" >"$T/data/vault.db"; echo "pending" >"$T/state/steps/apps.txt"
printf 'MODULES="base,apps,dns"\n' >"$T/config.env"; chmod 600 "$T/config.env"
sf() { PATH="$T/bin:$PATH" STATE_DIR="$T/state" BACKUP_DIR="$T/backups" SF_TEST_NOROOT=1 "$HERE/setup.sh" "$@"; }

echo "== dry run"
sf --remove apps -n --json -c "$T/config.env" 2>/dev/null >"$T/dry.json"
jq -e '.ok and .dry_run and (.stopped | length == 3) and (.removed | length == 4) and (.note | test("still in MODULES"))' "$T/dry.json" >/dev/null && ok "dry run: lists units, the compose project, files; warns the config still has it" || bad "dry: $(cat "$T/dry.json")"
[[ -f "$T/apps/compose.yaml" && ! -s "$T/calls.log" ]] && ok "dry run changed nothing" || bad "dry run acted: $(cat "$T/calls.log" 2>/dev/null)"

echo "== the real thing"
sf --remove apps -y 2>&1 | tee "$T/real.log" >/dev/null
[[ ! -e "$T/apps/compose.yaml" && ! -e "$T/sys/systemd/system/sf-apps.timer" && ! -e "$T/caddy/conf.d/apps.caddy" ]] && ok "its files are gone" || bad "files left"
grep -q 'systemctl disable --now sf-apps.timer' "$T/calls.log" && [[ "$(grep -n 'disable' "$T/calls.log" | head -1)" == *timer* ]] && ok "units stopped, the timer first" || bad "units: $(cat "$T/calls.log")"
grep -q "docker compose -f $T/apps/compose.yaml down --remove-orphans" "$T/calls.log" && ok "containers brought down" || bad "compose down"
grep -q 'systemctl reload caddy\|caddy reload' "$T/calls.log" && ok "Caddy reloaded" || bad "caddy not reloaded: $(cat "$T/calls.log")"
compgen -G "$T/backups/*compose.yaml*" >/dev/null && ok "files backed up first" || bad "no backup"
[[ -f "$T/data/vault.db" && -f "$T/sys/systemd/system/sf-ddns.service" ]] && ok "data and other modules' files kept" || bad "kept the wrong things"
! grep -q $'\tapps\t' "$T/state/managed.tsv" && grep -q $'\tddns\t' "$T/state/managed.tsv" && [[ ! -e "$T/state/steps/apps.txt" ]] && ok "manifest and pending steps cleaned for apps only" || bad "manifest/steps"
grep -q 'removed' "$T/real.log" && ok "says what it did" || bad "no summary"

echo "== refusals"
for m in ssh firewall user raid; do
  set +e; sf --remove "$m" -y >/dev/null 2>&1; rc=$?; set -e
  [[ $rc -ne 0 ]] || bad "--remove $m accepted"
done; ok "ssh, firewall, user, raid refused"
set +e; sf --remove nosuch -y >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "unknown module refused" || bad "unknown accepted"
grep -q "cannot be removed with --remove yet" <<<"$(sf --remove nas -n 2>&1)" && ok "a module that edits package configs (nas): refused, with why" || bad "nas accepted"
grep -q 'nothing recorded for photos' <<<"$(sf --remove photos -n 2>&1)" && ok "a module with nothing recorded: explains why" || bad "empty case"
[[ $fail -eq 0 ]] && echo "REMOVE TESTS PASSED" || { echo "REMOVE TESTS FAILED"; exit 1; }
