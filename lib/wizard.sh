#!/usr/bin/env bash
# Interactive mode: builds a config file with you, role by role, saves it (0600), then offers a
# dry run and runs serverforge with it.  Entry point: wizard_main FILE  (sudo ./setup.sh --wizard)
# shellcheck shell=bash
#
# - Defaults come from the file you are editing (if it exists), then from this machine.
# - Every answer is validated; a wrong one is asked again.
# - No passwords are asked: every module generates its own and stores them root-only.
# - Settings in an existing file that the wizard does not ask about are kept as they are.
# Answers are read from stdin and questions written to stderr, so it can be scripted and tested.

W_KEYS=()            # keys in the order they are written
declare -A W=()      # key -> value
declare -A W_SECT=() # key -> section heading
W_SECTION="general"
W_EOF=0

# ---------------------------------------------------------------- input helpers

_w_say()  { printf '%s\n' "$*" >&2; }
_w_head() { printf '\n%s== %s ==%s\n' "$C_BOLD" "$1" "$C_RST" >&2; W_SECTION="$1"; }
_w_note() { printf '%s  %s%s\n' "$C_DIM" "$*" "$C_RST" >&2; }

# read one line (or "" at end of input)
_w_read() {
  local line=""
  if [[ $W_EOF -eq 0 ]] && IFS= read -r line; then printf '%s' "$line"; return 0; fi
  W_EOF=1; printf ''
}
# when answers come from a file or pipe, show them after the question, as a person typing would
_w_echo() { [[ -t 0 ]] || printf '%s\n' "$1" >&2; }

_w_set() { # KEY VALUE : record a setting for the file
  local k="$1"
  [[ -n "${W[$k]+x}" ]] || W_KEYS+=("$k")
  W[$k]="$2"; W_SECT[$k]="$W_SECTION"
}

# current value of a setting: wizard answer, then the edited file / environment, then DEFAULT
_w_cur() { # KEY DEFAULT
  if [[ -n "${W[$1]+x}" ]]; then printf '%s' "${W[$1]}"; return; fi
  printf '%s' "${!1:-$2}"
}

# _w_ask KEY "question" DEFAULT [VALIDATOR] : ask, validate, record. "-" clears an optional value.
_w_ask() {
  local key="$1" q="$2" def="$3" check="${4:-}" ans tries=0
  while :; do
    if [[ -n "$def" ]]; then printf '%s? %s [%s]: ' "$C_BOLD" "$q$C_RST" "$def" >&2; else printf '%s? %s: ' "$C_BOLD" "$q$C_RST" >&2; fi
    ans="$(_w_read)"; _w_echo "$ans"
    ans="$(trim "$ans")"
    [[ -z "$ans" ]] && ans="$def"
    [[ "$ans" == "-" ]] && ans=""
    if [[ -z "$check" ]] || "$check" "$ans"; then _w_set "$key" "$ans"; return 0; fi
    tries=$((tries + 1))
    [[ $W_EOF -eq 1 || $tries -ge 5 ]] && die "no valid answer for: $q"
  done
}

# _w_yes "question" y|n : 0 for yes
_w_yes() {
  local q="$1" def="${2:-n}" ans
  while :; do
    printf '%s? %s [%s]: ' "$C_BOLD" "$q$C_RST" "$([[ $def == y ]] && echo Y/n || echo y/N)" >&2
    ans="$(_w_read)"; _w_echo "$ans"
    ans="$(trim "${ans,,}")"; [[ -z "$ans" ]] && ans="$def"
    case "$ans" in y|yes) return 0 ;; n|no) return 1 ;; esac
    _w_say "  please answer y or n"
    [[ $W_EOF -eq 1 ]] && die "no valid answer for: $q"
  done
}

# _w_pick "question" DEFAULT-NUMBER "label 1" "label 2" ... : prints the chosen number
_w_pick() {
  local q="$1" def="$2" ans i; shift 2
  _w_say "${C_BOLD}? $q${C_RST}"
  for ((i = 1; i <= $#; i++)); do _w_say "    $i) ${!i}"; done
  while :; do
    printf '  choice [%s]: ' "$def" >&2
    ans="$(_w_read)"; _w_echo "$ans"
    ans="$(trim "$ans")"; [[ -z "$ans" ]] && ans="$def"
    if [[ "$ans" =~ ^[0-9]+$ && "$ans" -ge 1 && "$ans" -le $# ]]; then printf '%s' "$ans"; return 0; fi
    _w_say "  pick a number from 1 to $#"
    [[ $W_EOF -eq 1 ]] && die "no valid answer for: $q"
  done
}

# ---------------------------------------------------------------- validators (message on failure)

_w_bad() { _w_say "  ${C_YEL}$*${C_RST}"; return 1; }
_wv_port()     { [[ "$1" =~ ^[0-9]+$ && "$1" -ge 1 && "$1" -le 65535 ]] || _w_bad "a port is a number from 1 to 65535"; }
_wv_host()     { [[ -z "$1" ]] || valid_hostname "$1" || _w_bad "letters, digits and '-' only (e.g. nas01), or '-' to keep the current name"; }
_wv_user()     { [[ "$1" =~ ^[a-z_][a-z0-9_.-]*$ && ${#1} -le 32 && "$1" != root ]] || _w_bad "lower-case letters, digits, '.', '_', '-' (not root)"; }
_wv_tz()       { [[ "$1" =~ ^[A-Za-z0-9_+/-]+$ ]] && { [[ ! -d /usr/share/zoneinfo ]] || [[ -f "/usr/share/zoneinfo/$1" ]]; } || _w_bad "not a known time zone (e.g. Europe/Rome, America/New_York, UTC)"; }
_wv_locale()   { [[ "$1" =~ ^[a-z]{2,3}_[A-Z]{2}\.UTF-8$ ]] || _w_bad "use the form xx_YY.UTF-8 (e.g. it_IT.UTF-8)"; }
_wv_domain()   { valid_hostname "$1" && [[ "$1" == *.* ]] || _w_bad "a full domain name, e.g. cloud.example.com"; }
_wv_email()    { [[ -z "$1" || "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || _w_bad "an e-mail address, e.g. you@example.com"; }
_wv_path()     { [[ "$1" == /* && "$1" != *[[:space:]\"\'\$\`\\]* ]] || _w_bad "an absolute path without spaces or quotes, e.g. /srv/media"; }
_wv_optpath()  { [[ -z "$1" ]] || _wv_path "$1"; }
_wv_github()   { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$ ]] || _w_bad "a GitHub user name"; }
_wv_names()    { local n; for n in $1; do [[ "$n" =~ ^[a-z][a-z0-9._-]*$ ]] || { _w_bad "'$n': lower-case names separated by spaces"; return 1; }; done; }
_wv_clients()  { local n; for n in $1; do [[ "$n" =~ ^[A-Za-z0-9_-]+$ ]] || { _w_bad "'$n': letters, digits, '-' and '_' only"; return 1; }; done; }
_wv_emails()   { local n; for n in $1; do [[ "$n" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || { _w_bad "'$n' is not an e-mail address"; return 1; }; done; }
_wv_shares()   { [[ "$1" =~ ^[A-Za-z0-9_-]+(,[A-Za-z0-9_-]+)*$ ]] || _w_bad "comma-separated names, e.g. public,family"; }
_wv_time()     { [[ "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || _w_bad "HH:MM, e.g. 04:00"; }
_wv_key() {
  [[ -n "$1" ]] || _w_bad "paste one public key line (ssh-ed25519 AAAA... you@laptop)" || return 1
  if have ssh-keygen; then ssh-keygen -l -f - <<<"$1" >/dev/null 2>&1 || _w_bad "that is not a valid public key"; return; fi
  [[ "$1" =~ ^(ssh-|ecdsa-|sk-) ]] || _w_bad "that does not look like a public key"
}
_wv_devices() {
  local d; [[ -n "$1" ]] || { _w_bad "at least two disks, e.g. /dev/sdb /dev/sdc"; return 1; }
  for d in $1; do [[ -b "$d" ]] || { _w_bad "$d is not a disk on this machine"; return 1; }; done
}

# ---------------------------------------------------------------- what this machine looks like

_w_detect_tz() {
  local tz=""
  tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  [[ -z "$tz" && -r /etc/timezone ]] && tz="$(</etc/timezone)"
  [[ -z "$tz" ]] && tz="$(readlink /etc/localtime 2>/dev/null | sed -n 's|.*/zoneinfo/||p' || true)"
  printf '%s' "${tz:-UTC}"
}
_w_detect_locale() {
  local l="${LC_ALL:-${LANG:-}}"
  [[ "$l" =~ ^[a-z]{2,3}_[A-Z]{2}\.(UTF-8|utf8)$ ]] && { printf '%s.UTF-8' "${l%%.*}"; return; }
  printf 'en_US.UTF-8'
}
_w_mem_gb() { awk '/MemTotal/ {printf "%d", $2/1024/1024 + 0.5}' /proc/meminfo 2>/dev/null || echo 0; }
_w_user_keys() { # USER : the user already has SSH keys installed
  local home; home="$(getent passwd "$1" 2>/dev/null | cut -d: -f6)"
  [[ -n "$home" && -s "$home/.ssh/authorized_keys" ]]
}
_w_on() { [[ " $W_ROLES " == *" $1 "* ]]; }
# y/n default: what the edited file says, else DEFAULT
_w_svc_def() { # SERVICE DEFAULT
  local cur="${MEDIA_SERVICES:-}"
  if [[ -z "$cur" ]]; then printf '%s' "$2"; elif [[ ",${cur// /}," == *",$1,"* ]]; then printf y; else printf n; fi
}
_w_yn_def() { # KEY VALUE-MEANING-YES DEFAULT
  local cur="${!1:-}"
  if [[ -z "$cur" ]]; then printf '%s' "$3"; elif [[ "$cur" == "$2" ]]; then printf y; else printf n; fi
}

# _w_access PREFIX "what" PORT [nolan] : HTTPS domain / LAN / SSH tunnel -> PREFIX_DOMAIN + PREFIX_BIND
_w_access() {
  local p="$1" what="$2" port="$3" def=3 n
  [[ -n "$(_w_cur "${p}_DOMAIN" "")" ]] && def=1
  [[ "$(_w_cur "${p}_BIND" 127.0.0.1)" != 127.0.0.1 && $def -eq 3 ]] && def=2
  n="$(_w_pick "How will you reach $what?" "$def" \
    "from anywhere, over HTTPS with my own domain (needs DNS + ports 80/443 open)" \
    "from my home network only (http://$(server_ip):$port)" \
    "only through an SSH tunnel or the VPN (most private)")"
  case "$n" in
    1) _w_ask "${p}_DOMAIN" "Domain name for $what" "$(_w_cur "${p}_DOMAIN" "")" _wv_domain
       _w_set "${p}_BIND" 127.0.0.1; W_NEED_CADDY=1 ;;
    2) local b="${4:-lan}"
       if ! ipv4_is_private "$(server_ip)"; then
         _w_note "no private LAN address found on this server: keeping it on localhost"; b=127.0.0.1
       fi
       _w_set "${p}_DOMAIN" ""; _w_set "${p}_BIND" "$b" ;;
    3) _w_set "${p}_DOMAIN" ""; _w_set "${p}_BIND" 127.0.0.1 ;;
  esac
}

# ---------------------------------------------------------------- the questions

_w_basics() {
  _w_head "This server"
  _w_ask HOSTNAME_NEW "Host name (Enter keeps '$(hostname -s 2>/dev/null || echo server)')" "$(_w_cur HOSTNAME_NEW "")" _wv_host
  _w_ask TIMEZONE "Time zone" "$(_w_cur TIMEZONE "$(_w_detect_tz)")" _wv_tz
  _w_ask LOCALE "Language / locale" "$(_w_cur LOCALE "$(_w_detect_locale)")" _wv_locale

  _w_head "Your admin account"
  local def_user; def_user="$(_w_cur ADMIN_USER "${SUDO_USER:-admin}")"; [[ "$def_user" == root ]] && def_user="admin"
  _w_ask ADMIN_USER "Admin user name (created if missing, gets sudo)" "$def_user" _wv_user
  local u="${W[ADMIN_USER]}" n def=2
  [[ -n "$(_w_cur ADMIN_SSH_PUBKEY "")" ]] && def=1
  [[ -n "$(_w_cur ADMIN_GITHUB_USER "")" ]] && def=2
  if _w_user_keys "$u"; then
    n="$(_w_pick "SSH key for $u (it already has keys installed)" 3 "add a key I paste now" "add my GitHub keys" "keep the installed keys")"
  else
    n="$(_w_pick "SSH key for $u (key login lets serverforge switch password login off safely)" "$def" "paste a public key now" "use my GitHub keys (github.com/<you>.keys)" "none for now (password login stays on)")"
  fi
  case "$n" in
    1) _w_ask ADMIN_SSH_PUBKEY "Public key (one line, from ~/.ssh/id_ed25519.pub on your computer)" "$(_w_cur ADMIN_SSH_PUBKEY "")" _wv_key
       _w_set ADMIN_GITHUB_USER "" ;;
    2) _w_ask ADMIN_GITHUB_USER "GitHub user name" "$(_w_cur ADMIN_GITHUB_USER "")" _wv_github
       _w_set ADMIN_SSH_PUBKEY "" ;;
    3) _w_set ADMIN_SSH_PUBKEY ""; _w_set ADMIN_GITHUB_USER "" ;;
  esac
  if _w_yes "sudo without typing a password (convenient, less safe)" "$([[ $(_w_cur ADMIN_PASSWORDLESS_SUDO no) == yes ]] && echo y || echo n)"; then
    _w_set ADMIN_PASSWORDLESS_SUDO yes; else _w_set ADMIN_PASSWORDLESS_SUDO no; fi

  _w_head "SSH, firewall, updates"
  _w_ask SSH_PORT "SSH port (moving it from 22 cuts log noise; the new port is checked before the old closes)" "$(_w_cur SSH_PORT 22)" _wv_port
  local lan="${SF_WIZARD_LAN-$(lan_cidr 2>/dev/null || true)}"   # SF_WIZARD_LAN: fixed answer for tests
  if [[ -n "$lan" ]]; then
    if _w_yes "Fully trust your home network $lan (every port open to it)" "$([[ -n $(_w_cur FW_ALLOW_FROM_LAN "") ]] && echo y || echo n)"; then
      _w_set FW_ALLOW_FROM_LAN auto; else _w_set FW_ALLOW_FROM_LAN ""; fi
  fi
  if _w_yes "Reboot automatically when an update needs it" "$([[ $(_w_cur AUTO_REBOOT no) == yes ]] && echo y || echo n)"; then
    _w_set AUTO_REBOOT yes
    _w_ask AUTO_REBOOT_TIME "At what time" "$(_w_cur AUTO_REBOOT_TIME 04:00)" _wv_time
  else
    _w_set AUTO_REBOOT no
  fi
}

# role -> modules, in menu order
W_ROLE_NAMES=(docker dockerui caddy media iptv nas vpn cloud photos dashboard backup raid)
W_ROLE_TEXT=(
  "Docker host            run containers"
  "Docker web UI          Portainer, manage containers in the browser"
  "Web server / HTTPS     Caddy reverse proxy with automatic certificates"
  "Media server           Jellyfin + Sonarr/Radarr/Prowlarr + downloaders, wired together"
  "Live TV channels       'cable TV' from your library in Jellyfin (Tunarr)"
  "NAS                    Samba shares (and NFS) for your LAN and VPN"
  "VPN                    WireGuard or Tailscale, to reach home from anywhere"
  "Cloud drive + office   Nextcloud + Collabora (Google Drive / Microsoft 365)"
  "Photos                 Immich (Google Photos)"
  "Dashboard              password-protected status page of everything on the box"
  "Backups                restic, nightly, with retention"
  "RAID                   build a disk array (ERASES the disks you choose)"
)

_w_roles() {
  _w_head "What should this server do?"
  local i def="" m cur
  cur=",$(_w_cur MODULES ""),"
  for i in "${!W_ROLE_NAMES[@]}"; do
    m="${W_ROLE_NAMES[$i]}"
    [[ "$cur" == *",$m,"* ]] && def+="$((i + 1)) "
    _w_say "$(printf '   %2d) %s' "$((i + 1))" "${W_ROLE_TEXT[$i]}")"
  done
  _w_note "The security baseline (updates, firewall, fail2ban, hardened SSH, kernel tuning) and the Anvil identity are always included."
  local ans ok
  while :; do
    printf '%s? Numbers separated by spaces (Enter for none)%s [%s]: ' "$C_BOLD" "$C_RST" "$(trim "$def")" >&2
    ans="$(_w_read)"; _w_echo "$ans"
    ans="$(trim "${ans//,/ }")"; [[ -z "$ans" ]] && ans="$def"
    W_ROLES="" ok=1
    for i in $ans; do
      if [[ "$i" =~ ^[0-9]+$ && "$i" -ge 1 && "$i" -le ${#W_ROLE_NAMES[@]} ]]; then W_ROLES+=" ${W_ROLE_NAMES[$((i - 1))]}"; else ok=0; fi
    done
    [[ $ok -eq 1 ]] && break
    _w_say "  numbers from 1 to ${#W_ROLE_NAMES[@]}, e.g. 1 4 11"
    [[ $W_EOF -eq 1 ]] && die "no valid answer for the roles"
  done
  W_ROLES+=" "
  # what the roles need
  for m in dockerui media iptv cloud photos; do _w_on "$m" && ! _w_on docker && { W_ROLES+="docker "; _w_note "added Docker (needed by $m)"; }; done
  if _w_on iptv && ! _w_on media; then W_ROLES+="media "; _w_note "added the media server (live TV is built from its Jellyfin)"; fi
  if _w_on media; then W_ROLES+="medialib "; _w_note "added the library catalog (medialib: every movie, episode and track, kept up to date)"; fi
  # a GPU on this machine: set it up for hardware transcoding (Jellyfin, live TV, Immich)
  if { _w_on media || _w_on iptv || _w_on photos; } && compgen -G "${SF_WIZARD_DRI:-/dev/dri}/renderD*" >/dev/null; then
    W_ROLES+="gpu "; _w_note "added GPU setup (this machine has one: hardware transcoding for video)"
  fi
  return 0
}

_w_role_questions() {
  if _w_on raid; then
    _w_head "RAID (destructive)"
    lsblk -dno NAME,SIZE,MODEL,TYPE 2>/dev/null | awk '$NF == "disk" {print "    /dev/" $0}' >&2 || true
    _w_note "Pick disks that hold nothing you need: everything on them is erased."
    _w_ask RAID_DEVICES "Disks for the array (space-separated)" "$(_w_cur RAID_DEVICES "")" _wv_devices
    _w_ask RAID_LEVEL "RAID level (1 = mirror, 5/6 = parity, 10)" "$(_w_cur RAID_LEVEL 1)" _wv_raidlevel
    _w_ask RAID_MOUNT "Mount it at" "$(_w_cur RAID_MOUNT /srv/storage)" _wv_path
    local c
    printf '%s? Type ERASE to confirm that all data on %s may be destroyed%s: ' "$C_BOLD" "${W[RAID_DEVICES]}" "$C_RST" >&2
    c="$(_w_read)"; _w_echo "$c"
    if [[ "$(trim "$c")" == ERASE ]]; then _w_set RAID_I_UNDERSTAND_DATA_LOSS yes
    else _w_set RAID_I_UNDERSTAND_DATA_LOSS no; _w_note "not confirmed: the raid module will refuse to run until RAID_I_UNDERSTAND_DATA_LOSS=yes"; fi
  fi

  if _w_on docker; then
    _w_head "Docker"
    _w_ask DOCKER_DATA_ROOT "Where Docker keeps images and volumes ('-' = default /var/lib/docker)" "$(_w_cur DOCKER_DATA_ROOT "")" _wv_optpath
  fi

  if _w_on media; then
    _w_head "Media server"
    local big="/srv"; _w_on raid && big="${W[RAID_MOUNT]}"
    _w_ask MEDIA_ROOT "Library folder (movies, tv, music, downloads go in here)" "$(_w_cur MEDIA_ROOT "$big/media")" _wv_path
    _w_ask MEDIA_CONFIG_ROOT "App settings folder" "$(_w_cur MEDIA_CONFIG_ROOT /srv/appdata)" _wv_path
    local svc="jellyfin,sonarr,radarr,prowlarr"
    _w_yes "Download torrents (qBittorrent)" "$(_w_svc_def qbittorrent y)" && svc+=",qbittorrent"
    _w_yes "Download from usenet (SABnzbd; needs a usenet provider)" "$(_w_svc_def sabnzbd y)" && svc+=",sabnzbd"
    _w_yes "Music too (Lidarr finds it, Navidrome plays it on your phone)" "$(_w_svc_def lidarr n)" && svc+=",lidarr,navidrome"
    _w_yes "Subtitles (Bazarr)" "$(_w_svc_def bazarr n)" && svc+=",bazarr"
    _w_yes "Request page for the family (Jellyseerr)" "$(_w_svc_def jellyseerr n)" && svc+=",jellyseerr"
    _w_yes "Cloudflare-protected indexers (FlareSolverr)" "$(_w_svc_def flaresolverr n)" && svc+=",flaresolverr"
    _w_set MEDIA_SERVICES "$svc"
    # Jellyfin for the TVs and phones at home (any address already set counts as yes and is kept)
    local jb; jb="$(_w_cur JELLYFIN_BIND 127.0.0.1)"
    if _w_yes "TVs and phones at home play from Jellyfin directly (on this server's LAN address; the apps find it by themselves)" "$([[ $jb != 127.0.0.1 ]] && echo y || echo n)"; then
      [[ "$jb" != 127.0.0.1 ]] || jb=lan; _w_set JELLYFIN_BIND "$jb"
    else
      _w_set JELLYFIN_BIND 127.0.0.1
    fi
    # torrents through a VPN tunnel (gluetun); the provider's details are secrets: a root-only file, not this config
    if [[ ",$svc," == *",qbittorrent,"* ]]; then
      local routes tun
      routes="$(_w_cur MEDIA_ROUTES "")"; tun="$(sed -n 's/.*\bqbittorrent=\([a-z0-9-]*\).*/\1/p' <<<"$routes")"
      [[ "$tun" == direct ]] && tun=""
      if _w_yes "Send the torrents through a VPN (recommended for public trackers; needs a VPN subscription)" "$([[ -n $tun ]] && echo y || echo n)"; then
        [[ -n "$tun" ]] || { tun=vpn; routes="$(trim "$(sed 's/\bqbittorrent=[a-z0-9-]*//' <<<"$routes") qbittorrent=vpn")"; }
        _w_note "The first run stops before the downloads start and leaves a template in /etc/serverforge/tunnels/$tun.env:"
        _w_note "fill in your VPN provider there (it stays root-only), then run again. Nothing downloads without the VPN."
      else
        routes="$(trim "$(sed 's/\bqbittorrent=[a-z0-9-]*//' <<<"$routes")")"
      fi
      _w_set MEDIA_ROUTES "$(tr -s ' ' <<<"$routes")"
    fi
    if _w_yes "Wire everything together automatically (API keys, download clients, indexers, Jellyfin)" "$([[ -z ${MODULES:-} || ,${MODULES// /}, == *,medialink,* ]] && echo y || echo n)"; then
      W_ROLES+="medialink "
      local loc="${W[LOCALE]%%.*}"
      _w_set JELLYFIN_UI_CULTURE "${loc/_/-}"; _w_set JELLYFIN_COUNTRY "${loc#*_}"; _w_set JELLYFIN_METADATA_LANG "${loc%%_*}"
      _w_note "Indexer and usenet accounts are asked for during the run (or put in /etc/serverforge/media later)."
    fi
  fi

  if _w_on iptv; then
    _w_head "Live TV channels"
    local e; e="$(_w_pick "Channel engine" "$([[ $(_w_cur IPTV_ENGINE tunarr) == ersatztv ]] && echo 2 || echo 1)" \
      "Tunarr (recommended: drag-and-drop schedules)" "ErsatzTV (more scheduling options)")"
    [[ $e == 2 ]] && _w_set IPTV_ENGINE ersatztv || _w_set IPTV_ENGINE tunarr
    _w_ask IPTV_FILLER_DIR "Folder for bumpers, idents, fake ads" "$(_w_cur IPTV_FILLER_DIR "${W[MEDIA_ROOT]}/filler")" _wv_path
    _w_note "Its web UI has no login, so it stays on localhost; you watch through Jellyfin."
  fi

  if _w_on nas; then
    _w_head "NAS"
    local root="/srv/storage"; _w_on raid && root="${W[RAID_MOUNT]}"
    _w_ask NAS_SHARE_ROOT "Folder that holds the shares" "$(_w_cur NAS_SHARE_ROOT "$root")" _wv_path
    _w_ask NAS_SAMBA_SHARES "Share names (comma-separated)" "$(_w_cur NAS_SAMBA_SHARES public)" _wv_shares
    if _w_yes "Also export over NFS (Linux clients)" "$(_w_yn_def NAS_ENABLE_NFS yes n)"; then _w_set NAS_ENABLE_NFS yes; else _w_set NAS_ENABLE_NFS no; fi
    _w_note "The Samba password is asked during the run (or generated with -y)."
  fi

  if _w_on vpn; then
    _w_head "VPN"
    local v; v="$(_w_pick "Which VPN" "$([[ $(_w_cur VPN_TYPE wireguard) == tailscale ]] && echo 2 || echo 1)" \
      "WireGuard (your own server; forward one UDP port on the router)" "Tailscale (no port forwarding; needs a Tailscale account)")"
    if [[ $v == 1 ]]; then
      _w_set VPN_TYPE wireguard
      _w_ask WG_CLIENTS "Devices to make configs for (space-separated, e.g. phone laptop)" "$(_w_cur WG_CLIENTS "phone laptop")" _wv_clients
      if _w_yes "Send ALL their traffic through home (not just home services)" "$(_w_yn_def WG_FULL_TUNNEL yes n)"; then _w_set WG_FULL_TUNNEL yes; else _w_set WG_FULL_TUNNEL no; fi
      _w_ask WG_ENDPOINT "Public name of your home, if you have one (dynamic DNS; '-' = detect the public IP)" "$(_w_cur WG_ENDPOINT "")"
    else
      _w_set VPN_TYPE tailscale
      _w_note "Without an auth key, the run prints a link to approve this server in your browser."
    fi
  fi

  if _w_on cloud; then
    _w_head "Cloud drive + office"
    _w_access CLOUD "your cloud drive" 8081
    local big="/srv"; _w_on raid && big="${W[RAID_MOUNT]}"
    _w_ask CLOUD_DATA "Folder for everyone's files" "$(_w_cur CLOUD_DATA "$big/cloud")" _wv_path
    _w_ask CLOUD_USERS "Family accounts (user names, space-separated; '-' for none)" "$(_w_cur CLOUD_USERS "")" _wv_names
    if _w_yes "Office documents in the browser (Collabora)" "$(_w_yn_def CLOUD_OFFICE collabora y)"; then _w_set CLOUD_OFFICE collabora; else _w_set CLOUD_OFFICE none; fi
  fi

  if _w_on photos; then
    _w_head "Photos"
    _w_access PHOTOS "your photos" 2283
    local big="/srv"; _w_on raid && big="${W[RAID_MOUNT]}"
    _w_ask PHOTOS_LIBRARY "Folder for the photo library" "$(_w_cur PHOTOS_LIBRARY "$big/photos")" _wv_path
    _w_ask PHOTOS_USERS "Family accounts (e-mail addresses, space-separated; '-' for none)" "$(_w_cur PHOTOS_USERS "")" _wv_emails
    local mem; mem="$(_w_mem_gb)"
    if _w_yes "Face recognition and smart search (this machine has ${mem} GB RAM; wants about 4)" "$(_w_yn_def PHOTOS_ML yes "$([[ $mem -ge 4 ]] && echo y || echo n)")"; then
      _w_set PHOTOS_ML yes; else _w_set PHOTOS_ML no; fi
  fi

  if _w_on dashboard; then
    _w_head "Dashboard"
    _w_access DASH "the dashboard" 8880 "$(server_ip)"
    [[ "${W[DASH_BIND]}" != 127.0.0.1 ]] && _w_note "On the LAN it is plain HTTP: your password crosses the network unencrypted."
  fi

  if _w_on backup; then
    _w_head "Backups"
    _w_note "A copy on the same disk does not survive the disk. Use another disk, a NAS (sftp:...) or the cloud (s3:..., b2:...)."
    _w_ask RESTIC_REPOSITORY "Where to keep backups ('-' = /var/backups/restic-repo on this disk)" "$(_w_cur RESTIC_REPOSITORY "")"
    _w_note "The backup password is generated and stored in /etc/restic/password: copy it somewhere safe after the run."
  fi

  if [[ ${W_NEED_CADDY:-0} -eq 1 ]] || _w_on caddy; then
    _w_head "HTTPS certificates"
    _w_on caddy || { W_ROLES+="caddy "; _w_note "added the web server (Caddy), which publishes the domains over HTTPS"; }
    _w_ask CADDY_EMAIL "E-mail for Let's Encrypt expiry notices ('-' for none)" "$(_w_cur CADDY_EMAIL "")" _wv_email
  fi
}
_wv_raidlevel() { [[ "$1" =~ ^(0|1|5|6|10)$ ]] || _w_bad "0, 1, 5, 6 or 10"; }

# ---------------------------------------------------------------- the file

_w_q() { local s="${1//\'/\'\\\'\'}"; printf "'%s'" "$s"; }

_w_modules() {
  local m out="base,user,ssh,firewall,fail2ban,updates,sysctl,anvil"
  for m in raid gpu docker dockerui vpn nas caddy medialib media medialink iptv cloud photos dashboard backup; do _w_on "$m" && out+=",$m"; done
  printf '%s' "$out"
}

_w_render() { # OLD-FILE : the new config on stdout
  local old="$1" k sect="" line
  printf '# serverforge configuration, made with  sudo ./setup.sh --wizard  on %s\n' "$(date '+%Y-%m-%d %H:%M')"
  printf '# Edit freely (see config.example.env for every option), or run the wizard again.\n\n'
  printf 'MODULES=%s\n' "$(_w_q "$(_w_modules)")"
  for k in "${W_KEYS[@]}"; do
    [[ "$k" == MODULES ]] && continue
    if [[ "${W_SECT[$k]}" != "$sect" ]]; then sect="${W_SECT[$k]}"; printf '\n# ---- %s ----\n' "$sect"; fi
    printf '%s=%s\n' "$k" "$(_w_q "${W[$k]}")"
  done
  # settings from the old file the wizard did not ask about: kept verbatim
  if [[ -f "$old" ]]; then
    local kept=()
    while IFS= read -r line; do
      [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)= ]] || continue
      k="${BASH_REMATCH[1]}"
      [[ "$k" == MODULES || -n "${W[$k]+x}" ]] && continue
      kept+=("$line")
    done <"$old"
    if [[ ${#kept[@]} -gt 0 ]]; then
      printf '\n# ---- kept from your previous config ----\n'
      printf '%s\n' "${kept[@]}"
    fi
  fi
}

# ---------------------------------------------------------------- main

wizard_main() {
  local file="$1"
  _w_say ""
  _w_say "${C_BOLD}serverforge $SERVERFORGE_VERSION: interactive setup${C_RST}"
  _w_say "A few questions, then you get a config file, a dry run, and the real run."
  _w_say "Press Enter to take the [default]; '-' clears an optional value."
  if [[ -f "$file" ]]; then
    _w_say "Editing $file: its values are the defaults."
    # shellcheck disable=SC1090
    . "$file"
  fi

  _w_basics
  _w_roles
  _w_role_questions

  local new; new="$(mktemp)"
  _w_render "$file" >"$new"
  _w_head "Your configuration"
  sed 's/^/    /' "$new" >&2
  # it must load cleanly, exactly as setup.sh will load it
  # shellcheck disable=SC1090
  if ! ( set -eu; . "$new" ) >/dev/null 2>&1; then rm -f "$new"; die "the generated config does not load; please report this"; fi

  if ! _w_yes "Save it to $file" y; then rm -f "$new"; _w_say "Nothing saved."; return 1; fi
  if [[ -f "$file" ]] && ! cmp -s "$new" "$file"; then
    cp -p "$file" "$file.bak-$(date +%Y%m%d-%H%M%S)"
    _w_note "previous version kept as $(basename "$file").bak-*"
  fi
  install -d "$(dirname "$file")"
  install -m 0600 "$new" "$file"; rm -f "$new"
  ok "saved $file (readable by root only: it may hold keys)"

  local n
  n="$(_w_pick "What now?" 1 "dry run first: show every change, change nothing (recommended)" "run it now" "stop here (run later with: sudo $0 -c $file)")"
  [[ $n == 3 ]] && return 0
  local self=("$FORGE_DIR/setup.sh" -c "$file")
  [[ $EUID -ne 0 ]] && have sudo && self=(sudo "${self[@]}")
  if [[ $n == 1 ]]; then
    "${self[@]}" -n </dev/null || { warn "the dry run reported a problem: fix the config and run the wizard again"; return 1; }
    _w_yes "Everything above looks right: run it for real now" n || { _w_say "Later:  sudo $0 -c $file"; return 0; }
  fi
  exec "${self[@]}"
}
