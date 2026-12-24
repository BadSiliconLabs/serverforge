#!/usr/bin/env bash
# anvil: the Anvil identity: the OS becomes "Anvil <distro>", an anvil logo + system screen at login, zsh with the anvil theme.
# shellcheck shell=bash
#
#   - /etc/os-release: NAME and PRETTY_NAME get "Anvil " in front ("Anvil Debian GNU/Linux 12
#     (bookworm)", "Anvil Ubuntu 24.04.1 LTS"). ID, ID_LIKE, versions and codenames are left exactly
#     as they are, so apt/dnf, Docker's repositories and upgrades keep working. Package upgrades
#     that put the distribution's file back are followed by an apt hook and a systemd path unit.
#     ANVIL_OS_NAME=no puts the original back. (tool: /usr/local/sbin/anvil-os)
#   - `anvil`: an anvil logo next to a system summary (OS, load, memory, disks, address, security,
#     containers, what needs attention, your support contact). Shown at every login; `anvil --plain`
#     prints a text report to paste into a support request. (/usr/local/bin/anvil)
#   - zsh + oh-my-zsh (one shared, root-owned copy in ANVIL_OMZ_DIR, updated on every run) with
#     the anvil theme, for ANVIL_ZSH_USERS. An existing ~/.zshrc is never rewritten.
#
# ANVIL_ROOT (default empty) prefixes every path this module writes, for tests.

ANVIL_SHARE="/usr/local/share/anvil"

# _anvil_rm FILE : remove a file this module wrote (never someone else's)
_anvil_rm() {
  [[ -f "$1" ]] && grep -q "managed by serverforge" "$1" || return 0
  log "removing $1"
  run rm -f "$1"
}

_anvil_passwd() { getent passwd "$1" | cut -d: -f"$2"; }

# _anvil_os_name : put "Anvil" in front of the OS name, and keep it there after upgrades
_anvil_os_name() {
  local R="${ANVIL_ROOT:-}" sd="${ANVIL_ROOT:-}/etc/systemd/system" units_changed=0
  if [[ "$DRY_RUN" == "1" ]]; then
    local base
    base="$( (. "$R/etc/os-release" >/dev/null 2>&1; printf '%s' "${ANVIL_BASE_PRETTY_NAME:-${PRETTY_NAME:-${NAME:-Linux}}}") )"
    log "[dry-run] would name this system: Anvil $base"
  else
    ANVIL_ROOT="$R" "$R/usr/local/sbin/anvil-os" apply
  fi

  if is_debian_family; then
    write_file "$R/etc/apt/apt.conf.d/99anvil-os" 0644 <<'EOF'
// managed by serverforge (anvil module): a base-files upgrade puts the distribution's
// /etc/os-release back; name the system "Anvil ..." again right after it.
DPkg::Post-Invoke { "[ ! -x /usr/local/sbin/anvil-os ] || /usr/local/sbin/anvil-os apply --quiet || true"; };
EOF
  fi
  if have systemctl; then
    write_file "$sd/anvil-os.service" 0644 <<'EOF'
# managed by serverforge (anvil module)
[Unit]
Description=Anvil: name the OS "Anvil <distribution>" in /etc/os-release
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/anvil-os apply --quiet

[Install]
WantedBy=multi-user.target
EOF
    [[ "$FILE_CHANGED" -eq 1 ]] && units_changed=1
    # any package manager: when an upgrade replaces os-release, name it again
    write_file "$sd/anvil-os.path" 0644 <<'EOF'
# managed by serverforge (anvil module)
[Unit]
Description=Anvil: rename the OS again when an upgrade replaces os-release

[Path]
PathChanged=/usr/lib/os-release
PathChanged=/etc/os-release
Unit=anvil-os.service

[Install]
WantedBy=paths.target
EOF
    [[ "$FILE_CHANGED" -eq 1 ]] && units_changed=1
    [[ $units_changed -eq 1 ]] && run systemctl daemon-reload
    run systemctl enable --quiet anvil-os.service
    run systemctl enable --now --quiet anvil-os.path
  fi
}

# _anvil_os_restore : the distribution's own name again
_anvil_os_restore() {
  local R="${ANVIL_ROOT:-}" sd="${ANVIL_ROOT:-}/etc/systemd/system"
  if [[ -f "$sd/anvil-os.path" ]] && have systemctl; then
    run systemctl disable --now --quiet anvil-os.path anvil-os.service || true
  fi
  _anvil_rm "$sd/anvil-os.path"
  _anvil_rm "$sd/anvil-os.service"
  _anvil_rm "$R/etc/apt/apt.conf.d/99anvil-os"
  if [[ "$DRY_RUN" == "1" ]]; then
    grep -qs '^ANVIL_BASE_NAME=' "$R/etc/os-release" && log "[dry-run] would restore the distribution's OS name"
  else
    ANVIL_ROOT="$R" "$R/usr/local/sbin/anvil-os" restore
  fi
  return 0
}

# _anvil_motd on|off : the Anvil screen at login
_anvil_motd() {
  local R="${ANVIL_ROOT:-}"
  if [[ "$1" == off ]]; then
    _anvil_rm "$R/etc/update-motd.d/05-anvil"
    _anvil_rm "$R/etc/profile.d/anvil-motd.sh"
    return 0
  fi
  if [[ -d "$R/etc/update-motd.d" ]]; then
    # Debian/Ubuntu: part of the login message (pam_motd), whatever the shell
    write_file "$R/etc/update-motd.d/05-anvil" 0755 <<'EOF'
#!/bin/sh
# managed by serverforge (anvil module): the Anvil screen at the top of the login message
[ -x /usr/local/bin/anvil ] && exec /usr/local/bin/anvil --motd
exit 0
EOF
    _anvil_rm "$R/etc/profile.d/anvil-motd.sh"
  else
    # elsewhere: once per interactive login shell (the anvil zshrc runs it too)
    write_file "$R/etc/profile.d/anvil-motd.sh" 0644 <<'EOF'
# managed by serverforge (anvil module): the Anvil screen once per interactive login
if [ -z "${ANVIL_MOTD_DONE:-}" ] && [ -x /usr/local/bin/anvil ]; then
  case "$-" in *i*) ANVIL_MOTD_DONE=1; export ANVIL_MOTD_DONE; /usr/local/bin/anvil --motd ;; esac
fi
EOF
  fi
}

# _anvil_zsh : zsh, oh-my-zsh, the anvil theme, and each user's shell
_anvil_zsh() {
  local R="${ANVIL_ROOT:-}" omz="${ANVIL_ROOT:-}$ANVIL_OMZ_DIR" p plugins=""
  pkg_install zsh git || { warn "could not install zsh/git: skipping the zsh setup"; return 0; }

  # one shared copy, owned by root (users cannot change what every shell runs)
  if [[ -f "$omz/oh-my-zsh.sh" ]]; then
    if [[ -d "$omz/.git" ]]; then
      run git -C "$omz" pull -q --ff-only || warn "could not update oh-my-zsh in $ANVIL_OMZ_DIR: the current copy is kept"
    fi
  elif [[ -d "$omz" && -n "$(ls -A "$omz" 2>/dev/null)" ]]; then
    warn "$ANVIL_OMZ_DIR exists but is not oh-my-zsh: left alone (set ANVIL_OMZ_DIR to another place)"
  else
    log "installing oh-my-zsh into $ANVIL_OMZ_DIR"
    run git clone -q --depth 1 "$ANVIL_OMZ_REPO" "$omz" \
      || warn "could not download oh-my-zsh from $ANVIL_OMZ_REPO: zsh gets the anvil prompt without it (re-run to retry)"
  fi

  for p in $ANVIL_ZSH_PLUGINS; do
    if [[ "$p" =~ ^[A-Za-z0-9_.-]+$ ]]; then plugins+="${plugins:+ }$p"; else warn "ignoring the oh-my-zsh plugin name '$p'"; fi
  done

  write_file "$R$ANVIL_SHARE/zsh/themes/anvil.zsh-theme" 0644 <"$FORGE_DIR/anvil/anvil.zsh-theme"
  write_file "$R$ANVIL_SHARE/zshrc" 0644 <<EOF
# managed by serverforge (anvil module): rewritten on every run.
# Your own settings go in ~/.zshrc, after the line that loads this file.
export ZSH="$ANVIL_OMZ_DIR"
ZSH_CUSTOM="$ANVIL_SHARE/zsh"
ZSH_THEME="anvil"
plugins=($plugins)
ZSH_CACHE_DIR="\${XDG_CACHE_HOME:-\$HOME/.cache}/oh-my-zsh"
[[ -d "\$ZSH_CACHE_DIR/completions" ]] || mkdir -p "\$ZSH_CACHE_DIR/completions" 2>/dev/null
zstyle ':omz:update' mode disabled   # the shared copy is updated by serverforge, as root
DISABLE_UNTRACKED_FILES_DIRTY="true" # keeps the prompt fast in big repositories

HISTFILE="\${HISTFILE:-\$HOME/.zsh_history}"
HISTSIZE=50000
SAVEHIST=50000
setopt hist_ignore_dups hist_ignore_space share_history

if [[ -r "\$ZSH/oh-my-zsh.sh" ]]; then
  source "\$ZSH/oh-my-zsh.sh"
else
  autoload -Uz compinit && compinit -d "\$ZSH_CACHE_DIR/zcompdump"
  source "\$ZSH_CUSTOM/themes/anvil.zsh-theme"
fi

alias ll='ls -alhF --color=auto'
alias dc='docker compose'

# where the login message cannot show the Anvil screen, show it at login
[[ -o login && -r /etc/profile.d/anvil-motd.sh ]] && emulate sh -c '. /etc/profile.d/anvil-motd.sh'
true
EOF

  local u home rc zsh_bin
  zsh_bin="$(command -v zsh 2>/dev/null || echo /usr/bin/zsh)"
  for u in $ANVIL_ZSH_USERS; do
    if ! getent passwd "$u" >/dev/null 2>&1; then
      if [[ "$DRY_RUN" == "1" ]]; then log "[dry-run] would set up zsh for $u"; else warn "user $u does not exist: no zsh for it"; fi
      continue
    fi
    home="$R$(_anvil_passwd "$u" 6)"
    rc="$home/.zshrc"
    if [[ ! -e "$rc" ]]; then
      write_file "$rc" 0644 <<EOF
# ~/.zshrc
# oh-my-zsh and the Anvil theme are set up by the file below, which serverforge keeps up to date.
source $ANVIL_SHARE/zshrc

# Your own settings go below this line.
EOF
      [[ "$DRY_RUN" == "1" ]] || chown "$u:$(id -gn "$u")" "$rc"
    elif ! grep -qF "$ANVIL_SHARE/zshrc" "$rc"; then
      warn "$u already has a ~/.zshrc, left as it is: add  source $ANVIL_SHARE/zshrc  to it for the Anvil prompt"
    fi
    if is_true "$ANVIL_ZSH_DEFAULT_SHELL" && [[ "$(_anvil_passwd "$u" 7)" != */zsh ]]; then
      if [[ "$DRY_RUN" != "1" && ! -x "$zsh_bin" ]]; then warn "zsh is not installed: $u keeps its shell"; continue; fi
      [[ -f "$R/etc/shells" ]] && ensure_line "$R/etc/shells" "$zsh_bin"   # normally done by the package
      log "login shell of $u: zsh"
      run usermod -s "$zsh_bin" "$u"
    fi
  done
  return 0
}

module_anvil() {
  cfg ANVIL_OS_NAME "yes"
  cfg ANVIL_MOTD "yes"
  cfg ANVIL_SUPPORT ""
  cfg ANVIL_ZSH "yes"
  cfg ANVIL_ZSH_USERS "${ADMIN_USER:-admin}"
  cfg ANVIL_ZSH_DEFAULT_SHELL "yes"
  cfg ANVIL_ZSH_PLUGINS "git sudo docker docker-compose systemd colored-man-pages"
  cfg ANVIL_OMZ_DIR "/opt/oh-my-zsh"
  cfg ANVIL_OMZ_REPO "https://github.com/ohmyzsh/ohmyzsh.git"
  local R="${ANVIL_ROOT:-}"
  [[ "$ANVIL_OMZ_DIR" == /* ]] || die "ANVIL_OMZ_DIR must be an absolute path (got '$ANVIL_OMZ_DIR')"

  write_file "$R/usr/local/bin/anvil" 0755 <"$FORGE_DIR/anvil/anvil"
  write_file "$R/usr/local/sbin/anvil-os" 0755 <"$FORGE_DIR/anvil/anvil-os"
  write_file "$R/etc/anvil/anvil.conf" 0644 <<EOF
# managed by serverforge (anvil module): rewritten on every run; set ANVIL_* in your config instead
ANVIL_SUPPORT=$(printf '%q' "$ANVIL_SUPPORT")
ANVIL_SERVERFORGE_VERSION=$(printf '%q' "${SERVERFORGE_VERSION:-}")
EOF
  # fastfetch (where installed) shows the anvil too: a system-wide config, unless someone else wrote one
  write_file "$R/etc/anvil/logo.txt" 0644 < <("$FORGE_DIR/anvil/anvil" --logo)
  local ff="$R/etc/xdg/fastfetch/config.jsonc"
  if [[ ! -e "$ff" ]] || grep -q 'managed by serverforge' "$ff"; then
    write_file "$ff" 0644 <<'EOF'
// managed by serverforge (anvil): the anvil logo for fastfetch. Your own ~/.config/fastfetch/config.jsonc wins.
{
  "$schema": "https://github.com/fastfetch-cli/fastfetch/raw/dev/doc/json_schema.json",
  "logo": { "type": "file", "source": "/etc/anvil/logo.txt", "color": { "1": "white" }, "padding": { "right": 2 } },
  "modules": ["title", "separator", "os", "host", "kernel", "uptime", "packages", "shell", "cpu", "gpu", "memory", "swap", "disk", "localip", "break"]
}
EOF
  else
    log "fastfetch: $ff is not ours, left alone"
  fi

  if is_true "$ANVIL_OS_NAME"; then _anvil_os_name; else _anvil_os_restore; fi
  if is_true "$ANVIL_MOTD"; then _anvil_motd on; else _anvil_motd off; fi
  if is_true "$ANVIL_ZSH"; then _anvil_zsh; fi
  return 0
}
