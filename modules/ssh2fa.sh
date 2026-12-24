#!/usr/bin/env bash
# ssh2fa: two-factor SSH logins: your key AND a code from an authenticator app (TOTP), switched on in two safe steps.
# shellcheck shell=bash
#
#   SSH_2FA="enroll"  makes a TOTP secret for each user in SSH_ALLOW_USERS (as that user, 0400) and puts
#                     a QR code and the emergency scratch codes in the manual steps. Nothing is enforced:
#                     add the account to your phone (Aegis, 2FAS, Google Authenticator ...) first.
#   SSH_2FA="yes"     enforces it: SSH asks for the key and then the code (no password). Refused while an
#                     allowed user has no secret yet; sshd -t checks the result, and a rejected config
#                     puts both files back.
#   SSH_2FA="no"      takes it out again.
# Debian/Ubuntu (libpam-google-authenticator). Keep a session open and test a new login after enabling.
# SSH2FA_SSHD_DIR / SSH2FA_PAM / SSH2FA_RUNAS (tests) move the files and the "run as user" command.

_2fa_home() { getent passwd "$1" 2>/dev/null | cut -d: -f6; }

module_ssh2fa() {
  cfg SSH_2FA "no"
  cfg SSH_ALLOW_USERS "${ADMIN_USER:-admin}"
  local sshd_dir="${SSH2FA_SSHD_DIR:-/etc/ssh}" pam="${SSH2FA_PAM:-/etc/pam.d/sshd}"
  local drop="$sshd_dir/sshd_config.d/00-serverforge-2fa.conf"   # sorts before 00-serverforge.conf: its values win
  [[ "$SSH_2FA" =~ ^(no|enroll|yes)$ ]] || die "SSH_2FA must be no, enroll or yes"

  if [[ "$SSH_2FA" == no ]]; then
    local changed=0
    if [[ -f "$drop" ]]; then run rm -f "$drop"; changed=1; fi
    if grep -q '# serverforge 2fa' "$pam" 2>/dev/null; then
      backup_file "$pam"
      [[ "$DRY_RUN" == 1 ]] || sed -i -e '/pam_google_authenticator.so.*# serverforge 2fa/d' -e 's/^#\(@include common-auth\) # serverforge 2fa$/\1/' "$pam"
      changed=1
    fi
    if [[ $changed -eq 1 && "$DRY_RUN" != 1 && -z "${SSH2FA_SSHD_DIR:-}" ]]; then
      sshd -t && { systemctl reload ssh 2>/dev/null || systemctl reload sshd; }
      log "two-factor SSH switched off"
    fi
    return 0
  fi
  is_debian_family || die "SSH_2FA is supported on Debian/Ubuntu only for now"
  pkg_install libpam-google-authenticator qrencode || die "libpam-google-authenticator is not available"

  # sf-2fa-qr USER: the QR code and scratch codes, shown on demand (never written to a log or a note)
  write_file "${SSH2FA_SBIN:-/usr/local/sbin}/sf-2fa-qr" 0700 <<'EOF'
#!/bin/sh
# managed by serverforge (ssh2fa): show a user's TOTP QR code and emergency codes (root only)
u="${1:?usage: sf-2fa-qr USER}"; h="$(getent passwd "$u" | cut -d: -f6)"; f="$h/.google_authenticator"
[ -r "$f" ] || { echo "no TOTP secret for $u (SSH_2FA=enroll creates it)"; exit 1; }
s="$(head -n1 "$f")"; host="$(hostname)"
echo "Scan with your authenticator app (account $u@$host):"
qrencode -t ANSIUTF8 "otpauth://totp/$u@$host?secret=$s&issuer=serverforge"
echo "Or type the key: $s"
echo "Emergency codes (each works once, keep them offline):"
grep -E '^[0-9]{8}$' "$f" | sed 's/^/  /'
EOF

  # ---- enroll: one secret per allowed user (never replaced: it is in their phone). Only in "enroll":
  # "yes" must never create a secret and enforce it in the same run (the user could not have it yet)
  local u home secret_file missing=() runas="${SSH2FA_RUNAS:-runuser -u}"
  [[ "$SSH_2FA" == enroll ]] && for u in $SSH_ALLOW_USERS; do
    [[ "$u" == root ]] && continue
    home="$(_2fa_home "$u")"; [[ -n "$home" ]] || { warn "user $u does not exist"; continue; }
    secret_file="$home/.google_authenticator"
    if [[ ! -s "$secret_file" ]]; then
      if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would create a TOTP secret for $u"; missing+=("$u"); continue; fi
      # time-based, no code reused, 3 logins per 30 s, a little clock drift allowed, 5 scratch codes
      $runas "$u" -- google-authenticator --time-based --disallow-reuse --force --rate-limit=3 --rate-time=30 \
        --window-size=3 --emergency-codes=5 --quiet --secret="$secret_file" >/dev/null \
        || { warn "could not create the TOTP secret for $u"; missing+=("$u"); continue; }
      chmod 0400 "$secret_file"
      log "TOTP secret created for $u: add it to your authenticator app (see the manual steps)"
    fi
  done

  if [[ "$SSH_2FA" == enroll ]]; then
    log "SSH_2FA=enroll: secrets ready, nothing enforced. Scan the QR codes, then set SSH_2FA=yes"
    return 0
  fi

  # ---- yes: enforce, but only when every allowed user can produce a code
  for u in $SSH_ALLOW_USERS; do
    [[ "$u" == root ]] && continue
    home="$(_2fa_home "$u")"
    [[ -s "$home/.google_authenticator" ]] || missing+=("$u")
  done
  [[ ${#missing[@]} -eq 0 ]] || die "not enforcing two-factor: no TOTP secret yet for ${missing[*]} (run with SSH_2FA=enroll first, add it to the phone, then SSH_2FA=yes)"
  [[ -r "$pam" ]] || die "$pam not found"

  local prev_pam prev_drop had_drop=0
  prev_pam="$(mktemp)"; cp -a "$pam" "$prev_pam"
  prev_drop="$(mktemp)"; if [[ -f "$drop" ]]; then cp -a "$drop" "$prev_drop"; had_drop=1; fi
  write_file "$drop" 0644 <<'EOF'
# managed by serverforge (ssh2fa): a key AND a code from the authenticator app
KbdInteractiveAuthentication yes
AuthenticationMethods publickey,keyboard-interactive
EOF
  local changed=$FILE_CHANGED
  if ! grep -q '# serverforge 2fa' "$pam"; then
    backup_file "$pam"
    if [[ "$DRY_RUN" != 1 ]]; then
      # the code replaces the password: the key already proved who you are
      sed -i 's/^@include common-auth$/#@include common-auth # serverforge 2fa/' "$pam"
      sed -i '1a auth required pam_google_authenticator.so # serverforge 2fa' "$pam"
    fi
    changed=1
  fi
  if [[ $changed -eq 1 && "$DRY_RUN" != 1 && -z "${SSH2FA_SSHD_DIR:-}" ]]; then
    if ! sshd -t; then
      warn "sshd rejected the two-factor config: putting the previous files back"
      cp -a "$prev_pam" "$pam"
      if [[ $had_drop -eq 1 ]]; then cp -a "$prev_drop" "$drop"; else rm -f "$drop"; fi
      rm -f "$prev_pam" "$prev_drop"
      return 1
    fi
    systemctl reload ssh 2>/dev/null || systemctl reload sshd
    ok "two-factor SSH on: key + code from the app"
    warn "keep this session open and test a NEW ssh login (key, then the 6-digit code) before logging out"
  fi
  rm -f "$prev_pam" "$prev_drop"
  return 0
}
