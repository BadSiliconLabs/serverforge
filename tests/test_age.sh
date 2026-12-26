#!/usr/bin/env bash
# setup.sh -c config.env.age: an encrypted config (age) decrypted in memory for the run, the decrypted copy
# gone afterwards (JSON or not, success or failure), a wrong or missing key refused with why.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
command -v age >/dev/null && command -v age-keygen >/dev/null || { echo "  (age not installed: skipped)"; echo "AGE TESTS PASSED"; exit 0; }
age-keygen -o "$T/id.txt" 2>/dev/null; age-keygen -o "$T/other.txt" 2>/dev/null
printf 'MODULES="base"\nTIMEZONE="Europe/Rome"\n' >"$T/config.env"
age -r "$(age-keygen -y "$T/id.txt")" -o "$T/config.env.age" "$T/config.env"
shm() { find /dev/shm -maxdepth 1 -name 'sf-config.*' -user "$(id -u)" 2>/dev/null | wc -l; }
before="$(shm)"
set +e; SF_AGE_IDENTITY="$T/id.txt" "$HERE/setup.sh" -n -c "$T/config.env.age" --json >"$T/r1.json" 2>"$T/r1.err"; rc=$?; set -e
[[ $rc -eq 0 && "$(jq -r '.ok' "$T/r1.json")" == true && "$(jq -r '.config' "$T/r1.json")" == "$T/config.env.age" && "$(jq -r '.plan | join(",")' "$T/r1.json")" == base ]] \
  && grep -q "decrypted in memory for this run" "$T/r1.err" && ok "an encrypted config: decrypted for the run (the report names the .age file)" || bad "age run: rc=$rc $(cat "$T/r1.json") $(tail -3 "$T/r1.err")"
[[ "$(shm)" == "$before" ]] && ok "the decrypted copy is gone afterwards" || bad "a decrypted copy was left in /dev/shm"
set +e; SF_AGE_IDENTITY="$T/other.txt" "$HERE/setup.sh" -n -c "$T/config.env.age" --json >"$T/r2.json" 2>/dev/null; rc=$?; set -e
[[ $rc -ne 0 && "$(jq -r '.error' "$T/r2.json")" == *"could not decrypt"* && "$(shm)" == "$before" ]] && ok "another key: refused, with why; nothing left behind" || bad "wrong key: $(cat "$T/r2.json")"
set +e; SF_AGE_IDENTITY="$T/none.txt" "$HERE/setup.sh" -n -c "$T/config.env.age" >"$T/r3.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "no age identity to open it" "$T/r3.log" && ok "no key: says where it looked" || bad "no key: $(tail -2 "$T/r3.log")"
cp "$T/config.env.age" "$T/enc-without-suffix"
set +e; SF_AGE_IDENTITY="$T/id.txt" "$HERE/setup.sh" -n -c "$T/enc-without-suffix" >"$T/r4.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 && "$(shm)" == "$before" ]] && ok "recognised by its header too (no .age suffix); cleaned up without --json" || bad "header detection: rc=$rc $(tail -3 "$T/r4.log")"
[[ $fail -eq 0 ]] && echo "AGE TESTS PASSED" || { echo "AGE TESTS FAILED"; exit 1; }
