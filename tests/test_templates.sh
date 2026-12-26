#!/usr/bin/env bash
# templates/*.env (setup.sh --template): each names only modules that exist and settings serverforge knows
# (documented in config.example.env: a typo would be silently ignored otherwise), and dry-runs cleanly.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mods=" $(sed -n 's/^ALL_MODULES=(\(.*\))$/\1/p' "$HERE/setup.sh") "
known="$(grep -oE '^[A-Z][A-Z0-9_]*=' "$HERE/config.example.env" | tr -d '=' | sort -u)"

[[ "$("$HERE/setup.sh" --template list --json | jq -r '.templates | length')" -ge 5 ]] && ok "--template list --json: the templates, with a description each" || bad "template list"
set +e; "$HERE/setup.sh" --template nosuch >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 2 ]] && ok "an unknown template: the list, exit 2" || bad "unknown template rc=$rc"
for f in "$HERE"/templates/*.env; do
  n="$(basename "$f" .env)"
  [[ "$("$HERE/setup.sh" --template "$n")" == "$(cat "$f")" ]] || bad "$n: --template does not print it"
  m="$(sed -n 's/^MODULES="\(.*\)"$/\1/p' "$f")"; badm=""
  for x in ${m//,/ }; do [[ "$mods" == *" $x "* ]] || badm+=" $x"; done
  unknown=""; for k in $(grep -oE '^[A-Z][A-Z0-9_]*=' "$f" | tr -d '='); do grep -qx "$k" <<<"$known" || unknown+=" $k"; done
  [[ -z "$badm" && -z "$unknown" ]] && ok "$n: modules and settings all known" || bad "$n: unknown modules:${badm:- none}; unknown settings:${unknown:- none}"
  # a dry run: a key for the admin (the templates leave it to you)
  sed 's|^ADMIN_SSH_PUBKEY=""|ADMIN_SSH_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test@example"|; s|^ADMIN_USER="admin"|ADMIN_USER="sftestadmin"|' "$f" >"$T/$n.env"
  chmod 600 "$T/$n.env"
  set +e; "$HERE/setup.sh" -n -c "$T/$n.env" --json >"$T/$n.json" 2>"$T/$n.err"; rc=$?; set -e
  [[ $rc -eq 0 && "$(jq -r .ok "$T/$n.json")" == true ]] && ok "$n: dry run clean ($(jq -r '.plan | length' "$T/$n.json") modules)" \
    || bad "$n: dry run rc=$rc $(jq -c '{error, failed}' "$T/$n.json" 2>/dev/null) $(grep -E 'FAIL|ERROR|die' "$T/$n.err" | head -3)"
done
[[ $fail -eq 0 ]] && echo "TEMPLATE TESTS PASSED" || { echo "TEMPLATE TESTS FAILED"; exit 1; }
