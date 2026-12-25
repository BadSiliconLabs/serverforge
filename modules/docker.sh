#!/usr/bin/env bash
# docker: install Docker Engine + compose plugin from Docker's official repo.
# shellcheck shell=bash

# _docker_daemon_json CURRENT_JSON DATA_ROOT SWARM(0/1) : our defaults under whatever is already set.
#  - log rotation is only added for the local/json-file drivers (others reject max-size/max-file);
#  - live-restore is left out on swarm nodes (dockerd refuses to start with both).
_docker_daemon_json() {
  jq --arg dr "$2" --argjson swarm "${3:-0}" '
    . as $cur
    | ($cur["log-driver"] // "local") as $drv
    | (if $drv == "local" or $drv == "json-file"
       then {"log-driver": $drv, "log-opts": ({"max-size": "10m", "max-file": "3"} * ($cur["log-opts"] // {}))}
       else {} end) as $logs
    | (if $swarm == 1 then {} else {"live-restore": true} end) + {"userland-proxy": false}
    | . * $cur * $logs
    | . + (if $dr != "" then {"data-root": $dr} else {} end)' <<<"$1"
}

module_docker() {
  cfg DOCKER_USERS ""
  cfg DOCKER_DATA_ROOT ""
  cfg DOCKER_APT_CODENAME ""     # override the release name used for Docker's apt repository

  if ! have docker; then
    if is_debian_family; then
      local distro="$OS_ID"
      case "$OS_ID" in
        ubuntu|debian) ;;
        raspbian) distro="debian" ;;
        *) # derivatives (mint, pop, etc.) -> fall back to ID_LIKE
          [[ "$OS_LIKE" == *ubuntu* ]] && distro="ubuntu" || distro="debian" ;;
      esac
      pkg_install ca-certificates curl gnupg
      run install -m 0755 -d /etc/apt/keyrings
      if [[ ! -s /etc/apt/keyrings/docker.asc ]]; then
        run curl -fsSL "https://download.docker.com/linux/${distro}/gpg" -o /etc/apt/keyrings/docker.asc
        run chmod a+r /etc/apt/keyrings/docker.asc
      fi
      # derivatives (Mint, Pop!_OS, Kali...) have their own codename; Docker's repo knows the parent's
      local codename
      if [[ "$distro" == "ubuntu" ]]; then
        codename="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}")"
      else
        codename="$(. /etc/os-release && echo "${DEBIAN_CODENAME:-${VERSION_CODENAME:-}}")"
      fi
      # rolling releases have no Debian codename of their own: use the current Debian stable
      [[ "$codename" == "kali-rolling" ]] && codename="trixie"
      [[ -n "$DOCKER_APT_CODENAME" ]] && codename="$DOCKER_APT_CODENAME"
      [[ -n "$codename" ]] || die "cannot work out the $distro release codename for Docker's repository (set DOCKER_APT_CODENAME)"
      local arch
      arch="$(dpkg --print-architecture)"
      write_file /etc/apt/sources.list.d/docker.list 0644 <<EOF
deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${distro} ${codename} stable
EOF
      _APT_UPDATED=1
      pkg_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    elif is_rhel_family; then
      pkg_install dnf-plugins-core || true
      run dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo \
        || run dnf config-manager addrepo --from-repofile=https://download.docker.com/linux/centos/docker-ce.repo
      pkg_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    else
      warn "docker module: falling back to distro packages for $PKG"
      case "$PKG" in
        pacman) pkg_install docker docker-compose ;;
        zypper) pkg_install docker docker-compose ;;
      esac
    fi
  else
    log "docker already installed: $(docker --version 2>/dev/null || echo unknown)"
  fi

  # daemon config: log rotation etc. as defaults; whatever daemon.json already says (registry mirrors,
  # GPU runtimes, your own log settings) is kept. DOCKER_DATA_ROOT, when set, always wins.
  have jq || pkg_install jq
  if [[ -n "$DOCKER_DATA_ROOT" ]]; then
    [[ "$DOCKER_DATA_ROOT" == /* ]] || die "DOCKER_DATA_ROOT must be an absolute path"
    run mkdir -p "$DOCKER_DATA_ROOT"
  fi
  local current="{}"
  if [[ -s /etc/docker/daemon.json ]]; then
    current="$(jq -c . /etc/docker/daemon.json 2>/dev/null)" || {
      warn "/etc/docker/daemon.json is not valid JSON; leaving it alone (docker will not start until it is fixed)"
      current=""
    }
  fi
  if [[ -n "$current" ]]; then
    local swarm=0 check=(true)
    [[ "$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null)" == "active" ]] && swarm=1
    # dockerd 23+ can check a config without starting: a bad merge must never stop every container
    if have dockerd && [[ "$(dockerd --help 2>&1 || true)" == *--validate* ]]; then check=(dockerd --validate --config-file {}); fi
    run install -d -m 0755 /etc/docker
    write_file_checked /etc/docker/daemon.json 0644 "${check[@]}" < <(_docker_daemon_json "$current" "$DOCKER_DATA_ROOT" "$swarm")
  else
    FILE_CHANGED=0
  fi

  svc_enable_now docker
  [[ "$FILE_CHANGED" -eq 1 ]] && svc_restart docker

  # group membership
  local u
  for u in $ADMIN_USER $DOCKER_USERS; do
    if id "$u" >/dev/null 2>&1; then
      run usermod -aG docker "$u"
    fi
  done

  # an app to its newer image, back to the old one by itself if the new one fails (the app and the weekly check use it)
  write_file "${DOCKER_SBIN:-/usr/local/sbin}/sf-app-update" 0755 <"$FORGE_DIR/docker/sf-app-update"
  # weekly: download newer images for serverforge's apps and tell you (DOCKER_UPDATE_CHECK); with
  # DOCKER_AUTO_UPDATE also update them, each going back to its old image if the new one does not come up
  cfg DOCKER_UPDATE_CHECK "yes"
  cfg DOCKER_AUTO_UPDATE "no"
  local sd="${DOCKER_UNITS:-/etc/systemd/system}" what="download newer app images (nothing is restarted) and report them" apply=""
  if is_true "$DOCKER_AUTO_UPDATE"; then what="download newer app images and update the apps (each goes back if it fails)"; apply=" --apply"; fi
  if is_true "$DOCKER_UPDATE_CHECK"; then
    write_file "${DOCKER_SBIN:-/usr/local/sbin}/sf-image-updates" 0755 <"$FORGE_DIR/docker/sf-image-updates"
    write_file "$sd/sf-image-updates.service" 0644 <<EOF
# managed by serverforge (docker)
[Unit]
Description=serverforge: $what
After=docker.service network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sf-image-updates$apply
Nice=10
EOF
    write_file "$sd/sf-image-updates.timer" 0644 <<'EOF'
# managed by serverforge (docker)
[Unit]
Description=serverforge: weekly check for newer app images

[Timer]
OnCalendar=Sun *-*-* 04:40
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
EOF
    if [[ -z "${DOCKER_UNITS:-}" ]] && have systemctl; then run systemctl daemon-reload; run systemctl enable --now --quiet sf-image-updates.timer; fi
  else
    if [[ -z "${DOCKER_UNITS:-}" ]] && have systemctl && [[ -f "$sd/sf-image-updates.timer" ]]; then run systemctl disable --now --quiet sf-image-updates.timer || true; fi
    run rm -f "$sd/sf-image-updates.timer" "$sd/sf-image-updates.service"
  fi
  return 0
}
