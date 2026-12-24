#!/usr/bin/env bash
# Drift detection: real runs record what write_file left in place (path, sha256, module, run); a
# module that succeeds forgets the files it no longer writes; --drift reports edited and missing files.
# Unit tests that source lib/common.sh without SF_MANIFEST record nothing.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mkdir -p "$T/state" "$T/etc"

# writes as module MOD in run RUN: FILE=CONTENT ...
as_run() (
  set -Eeuo pipefail
  export DRY_RUN=0 BACKUP_DIR="$T/backups" SF_MANIFEST="$T/state/managed.tsv" CURRENT_MODULE="$1" SF_RUN_ID="$2"
  shift 2
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"
  for kv in "$@"; do write_file "$T/etc/${kv%%=*}" 0644 <<<"${kv#*=}" >/dev/null; done
  sf_manifest_prune "$CURRENT_MODULE"
)
drift() { STATE_DIR="$T/state" "$HERE/setup.sh" --drift "$@" 2>/dev/null; }

as_run ssh r1 a.conf=one b.conf=two
as_run caddy r1 c.conf=three
[[ "$(wc -l <"$T/state/managed.tsv")" -eq 3 && "$(stat -c %a "$T/state/managed.tsv")" == 600 ]] && ok "real run records each managed file (root-only manifest)" || bad "manifest: $(cat "$T/state/managed.tsv")"
drift --json >"$T/d0.json" && jq -e '.ok and .tracked == 3 and .files == []' "$T/d0.json" >/dev/null && ok "untouched: no drift, exit 0" || bad "clean: $(cat "$T/d0.json")"
python3 "$HERE/schema/check.py" "$HERE/schema/drift.schema.json" <"$T/d0.json" && ok "matches schema/drift.schema.json" || bad "schema"

echo "hand edit" >>"$T/etc/a.conf"; rm "$T/etc/c.conf"
set +e; drift --json >"$T/d1.json"; rc=$?; set -e
jq -e '(.ok | not) and (.files | map("\(.state) \(.module) \(.path | split("/") | last)") | sort) == ["edited ssh a.conf", "missing caddy c.conf"]' "$T/d1.json" >/dev/null && [[ $rc -eq 1 ]] \
  && ok "a hand edit and a deleted file are reported, exit 1" || bad "drift: rc=$rc $(cat "$T/d1.json")"
python3 "$HERE/schema/check.py" "$HERE/schema/drift.schema.json" <"$T/d1.json" || bad "drift report does not match the schema"
set +e; drift >"$T/d1.txt"; set -e
grep -q '2 of 3 managed files changed' "$T/d1.txt" && grep -q 'edited .*ssh .*a.conf' "$T/d1.txt" && ok "plain text says what and what to do" || bad "text: $(cat "$T/d1.txt")"

# the next run puts a.conf back; ssh no longer writes b.conf (config changed): it is forgotten, not "missing"
as_run ssh r2 a.conf=one
rm -f "$T/etc/b.conf"
as_run caddy r2 c.conf=three
drift --json >"$T/d2.json" && jq -e '.ok and .tracked == 2' "$T/d2.json" >/dev/null && ok "re-run restores; files a module stopped writing are forgotten" || bad "after re-run: $(cat "$T/d2.json")"

# a failed module is not pruned: setup.sh only prunes after success (checked in setup.sh itself)
grep -q 'sf_manifest_prune "$m"' "$HERE/setup.sh" && grep -q 'MODULE_RC -eq 0' <<<"$(grep -B2 'sf_manifest_prune "$m"' "$HERE/setup.sh")" && ok "only a module that succeeded is pruned" || bad "prune not tied to success"

( export DRY_RUN=0 BACKUP_DIR="$T/backups"; unset SF_MANIFEST
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; write_file "$T/etc/x.conf" <<<x >/dev/null )
! grep -q x.conf "$T/state/managed.tsv" && ok "outside setup.sh (no SF_MANIFEST) nothing is recorded" || bad "recorded without SF_MANIFEST"
( export DRY_RUN=1 SF_MANIFEST="$T/state/managed.tsv" CURRENT_MODULE=ssh SF_RUN_ID=r3
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; write_file "$T/etc/y.conf" <<<y >/dev/null )
! grep -q y.conf "$T/state/managed.tsv" && ok "a dry run records nothing" || bad "dry run recorded"
grep -q 'no managed files recorded yet' <<<"$(STATE_DIR="$T/none" "$HERE/setup.sh" --drift 2>&1)" && ok "before any run: says so, exit 0" || bad "empty state"

[[ $fail -eq 0 ]] && echo "DRIFT TESTS PASSED" || { echo "DRIFT TESTS FAILED"; exit 1; }
