#!/usr/bin/env bash
# user: create admin user with sudo + SSH key.
# shellcheck shell=bash

_user_has_password() { user_has_password "$ADMIN_USER"; }

# Give the account a password when it has none: a pre-hashed one from the config, or ask (never on argv)
_user_set_password() {
  is_true "${ADMIN_PASSWORDLESS_SUDO:-no}" && return 0
  [[ "$DRY_RUN" == "1" ]] && return 0
  _user_has_password && return 0
  if [[ -n "${ADMIN_PASSWORD_HASH:-}" ]]; then
    [[ "$ADMIN_PASSWORD_HASH" == \$* ]] || die "ADMIN_PASSWORD_HASH must be a crypt hash (make one with: openssl passwd -6)"
    printf '%s:%s\n' "$ADMIN_USER" "$ADMIN_PASSWORD_HASH" | chpasswd -e
    ok "password set for $ADMIN_USER (from ADMIN_PASSWORD_HASH)"
    return 0
  fi
  is_interactive || return 0
  local p1 p2
  log "'$ADMIN_USER' has no password yet (sudo needs one)"
  for _ in 1 2 3; do
    p1="$(ask_secret "New password for $ADMIN_USER (empty = skip)")"
    [[ -n "$p1" ]] || return 0
    p2="$(ask_secret "Repeat password")"
    if [[ "$p1" == "$p2" ]]; then
      printf '%s:%s\n' "$ADMIN_USER" "$p1" | chpasswd && ok "password set for $ADMIN_USER"
      return 0
    fi
    warn "passwords differ, try again"
  done
}

# Ask for an SSH public key (paste it, or give a GitHub username) when none is configured or installed
_user_prompt_key() {
  is_interactive || return 0
  local home k
  home="$(getent passwd "$ADMIN_USER" 2>/dev/null | cut -d: -f6)" || home=""
  [[ -n "$home" && -s "$home/.ssh/authorized_keys" ]] && return 0
  log "no SSH key installed for '$ADMIN_USER'"
  k="$(ask_line "Paste your public key, or a GitHub username (empty = skip)")"
  [[ -n "$k" ]] || return 0
  if [[ "$k" =~ ^[A-Za-z0-9-]+$ ]]; then
    ADMIN_SSH_PUBKEY_URL="https://github.com/$k.keys"
  else
    ADMIN_SSH_PUBKEY="$k"
  fi
}

# _user_valid_keys TEXT : print the lines that are valid public keys; return 1 if any line is not
_user_valid_keys() {
  local line bad=0
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ -z "${line// }" || "$line" == \#* ]] && continue
    if have ssh-keygen; then
      if ssh-keygen -l -f - <<<"$line" >/dev/null 2>&1; then printf '%s\n' "$line"; else bad=1; fi
    elif [[ "$line" =~ ^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-[a-z0-9]+|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)\ [A-Za-z0-9+/=]+ ]]; then
      printf '%s\n' "$line"
    else
      bad=1
    fi
  done <<<"$1"
  return "$bad"
}

module_user() {
  cfg ADMIN_USER "admin"
  cfg ADMIN_SSH_PUBKEY ""
  cfg ADMIN_SSH_PUBKEY_URL ""
  cfg ADMIN_GITHUB_USER ""
  cfg ADMIN_PASSWORDLESS_SUDO "no"
  cfg ADMIN_PASSWORD_HASH ""

  have sudo || pkg_install sudo

  local sudo_group="sudo"
  getent group sudo >/dev/null 2>&1 || sudo_group="wheel"

  if ! id "$ADMIN_USER" >/dev/null 2>&1; then
    log "creating user $ADMIN_USER"
    # a group of that name already there (Ubuntu ships an "admin" group): useradd refuses to make it again,
    # so the user gets it as its own group
    local own_group=()
    getent group "$ADMIN_USER" >/dev/null 2>&1 && own_group=(-g "$ADMIN_USER")
    run useradd -m -s /bin/bash "${own_group[@]}" -G "$sudo_group" "$ADMIN_USER"
  else
    run usermod -aG "$sudo_group" "$ADMIN_USER"
  fi

  _user_set_password
  if [[ "$DRY_RUN" != "1" ]] && ! _user_has_password && ! is_true "$ADMIN_PASSWORDLESS_SUDO"; then
    warn "$ADMIN_USER has no password, so it cannot use sudo yet: sudo passwd $ADMIN_USER (or set ADMIN_PASSWORD_HASH / ADMIN_PASSWORDLESS_SUDO)"
  fi

  # collect key material: config key > config URL / GitHub user > interactive prompt
  [[ -z "$ADMIN_SSH_PUBKEY_URL" && -n "$ADMIN_GITHUB_USER" ]] && ADMIN_SSH_PUBKEY_URL="https://github.com/${ADMIN_GITHUB_USER}.keys"
  [[ -z "$ADMIN_SSH_PUBKEY" && -z "$ADMIN_SSH_PUBKEY_URL" ]] && _user_prompt_key
  local key="$ADMIN_SSH_PUBKEY"
  if [[ -z "$key" && -n "$ADMIN_SSH_PUBKEY_URL" ]]; then
    log "fetching public key from $ADMIN_SSH_PUBKEY_URL"
    if [[ "$DRY_RUN" != "1" ]]; then
      key="$(curl -fsSL --max-time 15 "$ADMIN_SSH_PUBKEY_URL" || true)"
      [[ -n "$key" ]] || warn "no keys found at $ADMIN_SSH_PUBKEY_URL"
    fi
  fi

  if [[ -n "$key" ]]; then
    local valid
    valid="$(_user_valid_keys "$key")" || die "the SSH key material for $ADMIN_USER contains a line that is not a valid public key"
    [[ -n "$valid" ]] || die "no usable public key in the SSH key material for $ADMIN_USER"
    local home group ssh_dir auth line
    home="$(getent passwd "$ADMIN_USER" | cut -d: -f6 || true)"
    home="${home:-/home/$ADMIN_USER}"
    group="$(id -gn "$ADMIN_USER" 2>/dev/null || echo "$ADMIN_USER")"
    ssh_dir="$home/.ssh"
    auth="$ssh_dir/authorized_keys"
    run install -d -m 700 -o "$ADMIN_USER" -g "$group" "$ssh_dir"
    run touch "$auth"
    while IFS= read -r line; do
      if ! grep -qxF -- "$line" "$auth" 2>/dev/null; then
        [[ "$DRY_RUN" == "1" ]] || printf '%s\n' "$line" >>"$auth"
        log "added SSH key: ${line:0:24}...${line: -16}"
      fi
    done <<<"$valid"
    run chown "$ADMIN_USER:$group" "$auth"
    run chmod 600 "$auth"
  elif [[ "$DRY_RUN" != "1" ]]; then
    local h
    h="$(getent passwd "$ADMIN_USER" | cut -d: -f6 || true)"
    [[ -n "$h" && -s "$h/.ssh/authorized_keys" ]] || warn "no SSH key for $ADMIN_USER; the ssh module will keep password login enabled"
  fi

  # passwordless sudo: on when asked, and removed again when switched off
  # (sudo ignores files in sudoers.d whose name contains a dot, so the name is sanitised)
  local sudoers="/etc/sudoers.d/90-serverforge-${ADMIN_USER//./_}"
  if is_true "$ADMIN_PASSWORDLESS_SUDO"; then
    if have visudo; then
      write_file_checked "$sudoers" 0440 visudo -cf {} <<EOF
# managed by serverforge (ADMIN_PASSWORDLESS_SUDO=yes)
$ADMIN_USER ALL=(ALL) NOPASSWD:ALL
EOF
    else
      write_file "$sudoers" 0440 <<EOF
# managed by serverforge (ADMIN_PASSWORDLESS_SUDO=yes)
$ADMIN_USER ALL=(ALL) NOPASSWD:ALL
EOF
    fi
  else
    local f
    for f in "$sudoers" "/etc/sudoers.d/90-$ADMIN_USER"; do
      if [[ -f "$f" ]] && grep -q "NOPASSWD" "$f" && { grep -q "managed by serverforge" "$f" || [[ "$f" == "/etc/sudoers.d/90-$ADMIN_USER" ]]; }; then
        if [[ "$DRY_RUN" != "1" ]] && ! _user_has_password; then
          warn "ADMIN_PASSWORDLESS_SUDO is off, but $ADMIN_USER has no password: keeping $f so sudo keeps working. Set a password, then re-run."
          continue
        fi
        log "ADMIN_PASSWORDLESS_SUDO is off: removing $f"
        run rm -f "$f"
      fi
    done
  fi
  return 0
}
