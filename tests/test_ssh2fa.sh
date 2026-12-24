#!/usr/bin/env bash
# ssh2fa in a scratch dir: enroll creates secrets (never replaced) and enforces nothing; yes refuses while
# a user has no secret, then writes the sshd drop-in (sorted before 00-serverforge.conf) and swaps the
# password for the code in PAM; no puts PAM back exactly. (The real login test ran on a Debian 12 VM.)
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
ME="sf2fa-user"   # never root: the module rightly skips root (it cannot use the code), so as root the test would prove nothing
mkdir -p "$T/bin" "$T/ssh/sshd_config.d" "$T/sbin" "$T/home"
printf '#!/bin/sh\nexit 0\n' >"$T/bin/dpkg"
# stand-in for "runuser -u USER -- google-authenticator ... --secret=FILE": writes a secret file
printf '%s\n' '#!/usr/bin/env bash' \
  'for a in "$@"; do [[ "$a" == --secret=* ]] && f="${a#--secret=}"; done' \
  "printf 'JBSWY3DPEHPK3PXP\\n\" TOTP_AUTH\\n12345678\\n' >\"\$f\"" >"$T/runas"
chmod +x "$T/bin/dpkg" "$T/runas"
printf '%s\n' '# PAM configuration for the Secure Shell service' '@include common-auth' \
  'account    required     pam_nologin.so' '@include common-account' >"$T/pam"
cp "$T/pam" "$T/pam.orig"
run2fa() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=ssh2fa
  export SSH2FA_SSHD_DIR="$T/ssh" SSH2FA_PAM="$T/pam" SSH2FA_RUNAS="$T/runas" SSH2FA_SBIN="$T/sbin" SSH_ALLOW_USERS="$ME"
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  # shellcheck disable=SC1091
  . "$HERE/modules/ssh2fa.sh"
  _2fa_home() { echo "$T/home"; }   # never the real home
  module_ssh2fa
)
D="$T/ssh/sshd_config.d/00-serverforge-2fa.conf" S="$T/home/.google_authenticator"
set +e; run2fa SSH_2FA=yes >"$T/r0.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "no TOTP secret yet for $ME" "$T/r0.log" && [[ ! -e "$D" ]] && cmp -s "$T/pam" "$T/pam.orig" && ok "yes before enroll: refused, nothing changed" || bad "enforced without secrets: $(tail -3 "$T/r0.log")"
run2fa SSH_2FA=enroll >"$T/r1.log" 2>&1 || { bad "enroll failed"; tail "$T/r1.log"; }
[[ -s "$S" && "$(stat -c %a "$S")" == 400 ]] && ok "enroll: secret created, 0400" || bad "secret file"
[[ ! -e "$D" ]] && cmp -s "$T/pam" "$T/pam.orig" && ok "enroll enforces nothing" || bad "enroll changed sshd/pam"
[[ "$(stat -c %a "$T/sbin/sf-2fa-qr")" == 700 ]] && ok "QR helper root-only (secrets only shown on demand)" || bad "qr helper"
chmod 600 "$S"; printf 'ALREADY-IN-PHONE\n' >"$S"; run2fa SSH_2FA=enroll >/dev/null 2>&1
[[ "$(head -1 "$S")" == ALREADY-IN-PHONE ]] && ok "an existing secret is never replaced" || bad "secret replaced"
run2fa SSH_2FA=yes >"$T/r2.log" 2>&1 || { bad "enforce failed"; tail "$T/r2.log"; }
grep -qx 'AuthenticationMethods publickey,keyboard-interactive' "$D" && grep -qx 'KbdInteractiveAuthentication yes' "$D" && ok "sshd: key AND code" || bad "drop-in"
[[ "$(printf '%s\n' 00-serverforge.conf 00-serverforge-2fa.conf | LC_ALL=C sort | head -1)" == 00-serverforge-2fa.conf ]] && ok "the drop-in sorts first (sshd keeps the first value)" || bad "drop-in order"
grep -q '^auth required pam_google_authenticator.so # serverforge 2fa$' <<<"$(sed -n 2p "$T/pam")" && grep -qx '#@include common-auth # serverforge 2fa' "$T/pam" && ok "PAM: the code instead of the password" || bad "pam: $(cat "$T/pam")"
cp "$T/pam" "$T/pam.2"; run2fa SSH_2FA=yes >/dev/null 2>&1
cmp -s "$T/pam" "$T/pam.2" && ok "second run: PAM changed once only" || bad "pam changed twice"
run2fa SSH_2FA=no >/dev/null 2>&1
cmp -s "$T/pam" "$T/pam.orig" && [[ ! -e "$D" ]] && ok "no: PAM restored exactly, drop-in removed" || bad "not restored: $(diff "$T/pam.orig" "$T/pam")"
[[ $fail -eq 0 ]] && echo "SSH2FA TESTS PASSED" || { echo "SSH2FA TESTS FAILED"; exit 1; }
