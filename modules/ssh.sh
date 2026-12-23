#!/usr/bin/env bash
# ssh: harden sshd via a drop-in config, with lockout protection.
# shellcheck shell=bash
#
# Lockout rules (checked against the real machine, every run):
#   - password logins stay ON until an allowed user who can actually log in has an SSH key;
#   - root login and AllowUsers are only restricted when an allowed user can log in AND use sudo
#     (root only counts if SSH_PERMIT_ROOT still lets it in);
#   - a new port must be free, is opened in the firewall (and SELinux) before sshd moves to it,
#     and an SSH server must answer on it afterwards; otherwise the old config is put back,
#     re-applied, and the module fails (your current session stays open throughout).

_ssh_home()         { getent passwd "$1" 2>/dev/null | cut -d: -f6; }
_ssh_has_key()      { local h; h="$(_ssh_home "$1")"; [[ -n "$h" && -s "$h/.ssh/authorized_keys" ]]; }
_ssh_has_password() { user_has_password "$1"; }

# sudo itself is the authority on who may use it (groups, %admin, includes, NOPASSWD rules...)
_ssh_can_sudo() {
  local u="$1" out
  [[ "$u" == "root" ]] && return 0
  out="$(sudo -n -l -U "$u" 2>/dev/null)" || return 1
  grep -q "may run the following commands" <<<"$out" || return 1
  _ssh_has_password "$u" && return 0
  grep -q "NOPASSWD" <<<"$out"
}

# could USER still log in with the settings about to be written? (pw = the PasswordAuthentication value)
_ssh_can_login() {
  local u="$1" pw="$2"
  if [[ "$u" == "root" ]]; then
    case "$SSH_PERMIT_ROOT" in
      yes) _ssh_has_key root || { [[ "$pw" == "yes" ]] && _ssh_has_password root; } ;;
      prohibit-password|without-password) _ssh_has_key root ;;
      *) return 1 ;;
    esac
    return
  fi
  _ssh_has_key "$u" || { [[ "$pw" == "yes" ]] && _ssh_has_password "$u"; }
}

# effective sshd settings (ports, listen address), as sshd itself resolves them
_ssh_effective() { "$SSHD_BIN" -T -f "$SSHD_DIR_EFF/sshd_config" 2>/dev/null; }
_ssh_ports()     { _ssh_effective | awk '$1 == "port" { print $2 }'; }
_ssh_probe_host() {
  local a
  a="$(_ssh_effective | awk '$1 == "listenaddress" { print $2; exit }')" || a=""
  a="${a%:*}"; a="${a#[}"; a="${a%]}"
  case "$a" in ""|0.0.0.0) echo 127.0.0.1 ;; "::") echo ::1 ;; *) echo "$a" ;; esac
}

# _ssh_banner HOST PORT : an SSH server (not just anything) answers there
_ssh_banner() {
  local line=""
  { exec 3<>"/dev/tcp/$1/$2"; } 2>/dev/null || return 1
  IFS= read -r -t 5 line <&3 || true
  exec 3<&- 3>&-
  [[ "$line" == SSH-* ]]
}

# Open the port before sshd moves there, so the next login is not blocked.
_ssh_open_port() {
  if ufw_active; then
    run ufw allow "${SSH_PORT}/tcp" comment 'ssh'
  elif have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    run firewall-cmd --permanent --add-port="${SSH_PORT}/tcp"
    run firewall-cmd --add-port="${SSH_PORT}/tcp"
  fi
  # SELinux (RHEL family) only lets sshd bind ports labelled ssh_port_t
  if [[ "$SSH_PORT" != "22" ]] && have getenforce && [[ "$(getenforce 2>/dev/null)" != "Disabled" ]]; then
    have semanage || pkg_install policycoreutils-python-utils || true
    have semanage || { warn "SELinux is on and semanage is missing: sshd could not bind port $SSH_PORT"; return 1; }
    if ! semanage port -l 2>/dev/null | awk '$1 == "ssh_port_t"' | grep -qwE "$SSH_PORT"; then
      run semanage port -a -t ssh_port_t -p tcp "$SSH_PORT" || run semanage port -m -t ssh_port_t -p tcp "$SSH_PORT" || return 1
    fi
  fi
  return 0
}

# _ssh_apply PORT : make sshd pick up the config and prove an SSH server answers on PORT.
# Ubuntu 22.10+ starts sshd from ssh.socket, which owns the listening port: a systemd generator
# rebuilds it from sshd_config on daemon-reload.
_ssh_apply() {
  local port="$1" host _
  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    systemctl daemon-reload || return 1
    systemctl restart ssh.socket || return 1
    systemctl try-reload-or-restart ssh.service || true
  else
    local unit="ssh"
    svc_exists ssh || unit="sshd"
    systemctl reload "$unit" 2>/dev/null || systemctl restart "$unit" || return 1
  fi
  host="$(_ssh_probe_host)"
  for _ in 1 2 3 4 5 6; do
    _ssh_banner "$host" "$port" && return 0
    sleep 1
  done
  return 1
}

module_ssh() {
  cfg SSH_PORT "22"
  cfg SSH_PERMIT_ROOT "no"
  cfg SSH_PASSWORD_AUTH "no"
  cfg SSH_ALLOW_USERS "$ADMIN_USER"
  case "$SSH_PERMIT_ROOT" in
    no|yes|prohibit-password|without-password|forced-commands-only) ;;
    *) die "SSH_PERMIT_ROOT must be no, prohibit-password or yes (got '$SSH_PERMIT_ROOT')" ;;
  esac

  pkg_install openssh-server || true
  SSHD_BIN="$(command -v sshd || echo /usr/sbin/sshd)"
  SSHD_DIR_EFF="${SSHD_DIR:-/etc/ssh}"
  local dir="$SSHD_DIR_EFF"

  # 1) password logins stay on until someone who can log in has a key
  local u have_key=0
  for u in $SSH_ALLOW_USERS; do
    [[ "$u" == "root" && ! "$SSH_PERMIT_ROOT" =~ ^(yes|prohibit-password|without-password)$ ]] && continue
    if _ssh_has_key "$u"; then have_key=1; fi
  done
  local pw_val="no"
  if is_true "$SSH_PASSWORD_AUTH"; then
    pw_val="yes"
  elif [[ $have_key -eq 0 ]]; then
    [[ "$DRY_RUN" == "1" ]] || warn "no authorized_keys found for: $SSH_ALLOW_USERS -> keeping password authentication ON to avoid lockout"
    pw_val="yes"
  fi

  # 2) someone must be able to log in AND become root before root login is switched off
  local admin_ok=0 root_line="PermitRootLogin $SSH_PERMIT_ROOT" allow_line="" note=""
  for u in $SSH_ALLOW_USERS; do
    if _ssh_can_login "$u" "$pw_val" && _ssh_can_sudo "$u"; then admin_ok=1; fi
  done
  [[ -n "$SSH_ALLOW_USERS" ]] && allow_line="AllowUsers $SSH_ALLOW_USERS"
  if [[ $admin_ok -eq 0 ]]; then
    [[ "$DRY_RUN" == "1" ]] || warn "none of [$SSH_ALLOW_USERS] can both log in and use sudo yet (missing key/password or sudo rights). Root login and AllowUsers are left unchanged so you keep a way in; fix the user, then re-run: sudo ./setup.sh -m ssh"
    root_line=""; allow_line=""
    note="# serverforge: admin-not-ready (root login and AllowUsers not restricted yet)"
  fi

  # 3) a new port must be free: if another program holds it, sshd cannot bind it, yet the port
  #    would look open and the firewall would then close the old one
  local old_ports=""
  if [[ "$DRY_RUN" != "1" ]]; then
    mkdir -p /run/sshd
    old_ports="$(_ssh_ports | tr '\n' ' ')" || old_ports=""
    if [[ " $old_ports " != *" $SSH_PORT "* ]] && tcp_listening "$SSH_PORT"; then
      die "port $SSH_PORT is already used by another program; choose another SSH_PORT (sshd stays on ${old_ports:-22})"
    fi
  fi

  # make sure the main config includes drop-ins (first value wins in sshd, so 00- beats cloud-init's 50-)
  if [[ -f "$dir/sshd_config" ]] && ! grep -qE "^\s*Include\s+$dir/sshd_config\.d/\*\.conf" "$dir/sshd_config"; then
    log "adding Include for sshd_config.d"
    backup_file "$dir/sshd_config"
    [[ "$DRY_RUN" == "1" ]] || sed -i "1i Include $dir/sshd_config.d/*.conf" "$dir/sshd_config"
  fi
  run mkdir -p "$dir/sshd_config.d"

  # keep the current drop-in so a rejected change can be undone exactly
  local conf="$dir/sshd_config.d/00-serverforge.conf" prev had_prev=0
  prev="$(mktemp)"
  if [[ -f "$conf" ]]; then cp -a "$conf" "$prev"; had_prev=1; fi

  write_file "$conf" 0644 < <(grep -v '^$' <<EOF
# managed by serverforge
$note
Port $SSH_PORT
$root_line
PasswordAuthentication $pw_val
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitEmptyPasswords no
MaxAuthTries 4
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding yes
UsePAM yes
$allow_line
EOF
)

  if [[ "$FILE_CHANGED" -eq 1 && "$DRY_RUN" != "1" ]]; then
    local failed=""
    if ! "$SSHD_BIN" -t -f "$dir/sshd_config"; then
      failed="sshd rejected the new config"
    elif ! _ssh_open_port; then
      failed="could not prepare port $SSH_PORT (firewall/SELinux)"
    elif ! _ssh_apply "$SSH_PORT"; then
      failed="no SSH server answered on port $SSH_PORT after the change"
    fi
    if [[ -n "$failed" ]]; then
      warn "$failed: putting the previous sshd config back"
      if [[ $had_prev -eq 1 ]]; then cp -a "$prev" "$conf"; else rm -f "$conf"; fi
      rm -f "$prev"
      local back="${old_ports%% *}"
      if _ssh_apply "${back:-22}"; then
        warn "sshd answers on its previous settings again (port ${back:-22}). Details:  journalctl -u ssh -u sshd -n 50"
      else
        warn "no SSH server answers on port ${back:-22} either. Do NOT close this session: check  journalctl -u ssh -u sshd -n 50"
      fi
      return 1
    fi
    ok "sshd reloaded (port $SSH_PORT, password auth: $pw_val${note:+, root login unchanged})"
    warn "keep this session open and test a NEW ssh connection before logging out"
  elif [[ "$DRY_RUN" != "1" ]]; then
    _ssh_open_port || warn "could not open port $SSH_PORT in the firewall/SELinux"
  fi
  rm -f "$prev"
  return 0
}
