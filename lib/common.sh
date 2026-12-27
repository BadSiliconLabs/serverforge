#!/usr/bin/env bash
# lib/common.sh - shared helpers for serverforge modules.
# shellcheck shell=bash
# shellcheck disable=SC2034  # variables here are consumed by sourcing modules

# ---------- logging ----------
if [[ -t 1 ]]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_DIM=$'\033[2m'; C_BOLD=$'\033[1m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_DIM=""; C_BOLD=""; C_RST=""
fi

log()  { printf '%s[%s]%s %s\n' "$C_BLU" "${CURRENT_MODULE:-forge}" "$C_RST" "$*"; }
ok()   { printf '%s[%s]%s %s\n' "$C_GRN" "${CURRENT_MODULE:-forge}" "$C_RST" "$*"; }
warn() { printf '%s[%s] WARN:%s %s\n' "$C_YEL" "${CURRENT_MODULE:-forge}" "$C_RST" "$*" >&2; }
die()  { SF_ERROR="$*"; printf '%s[%s] ERROR:%s %s\n' "$C_RED" "${CURRENT_MODULE:-forge}" "$C_RST" "$*" >&2; exit 1; }

# ---------- execution ----------
DRY_RUN="${DRY_RUN:-0}"

# run CMD...  : execute, or just print in dry-run mode
run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '%s[dry-run]%s %s\n' "$C_DIM" "$C_RST" "$*"
    return 0
  fi
  "$@"
}

have() { command -v "$1" >/dev/null 2>&1; }

require_root() {
  [[ $EUID -eq 0 ]] || die "must run as root (try: sudo $0 ...)"
}

# ---------- OS detection ----------
OS_ID=""; OS_LIKE=""; OS_VERSION=""; OS_CODENAME=""; PKG=""

detect_os() {
  # shellcheck disable=SC2034  # OS_* vars are consumed by modules
  [[ -r /etc/os-release ]] || die "/etc/os-release missing; unsupported system"
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_LIKE="${ID_LIKE:-}"
  OS_VERSION="${VERSION_ID:-}"
  OS_CODENAME="${VERSION_CODENAME:-}"
  if have apt-get; then
    PKG="apt"
  elif have dnf; then
    PKG="dnf"
  elif have yum; then
    PKG="yum"
  elif have pacman; then
    PKG="pacman"
  elif have zypper; then
    PKG="zypper"
  else
    die "no supported package manager found (apt/dnf/yum/pacman/zypper)"
  fi
}

is_debian_family() { [[ "$PKG" == "apt" ]]; }
is_rhel_family()   { [[ "$PKG" == "dnf" || "$PKG" == "yum" ]]; }

# ---------- packages ----------
# ensure_epel: on RHEL-family systems (AlmaLinux, Rocky, RHEL, CentOS Stream; not Fedora), Fedora's EPEL
# repository, where packages like fail2ban and msmtp live. Alma/Rocky ship epel-release in their own extras.
ensure_epel() {
  is_rhel_family || return 0
  [[ "${OS_ID:-}" == fedora ]] && return 0
  pkg_installed epel-release && return 0
  log "enabling EPEL (Fedora's Extra Packages for Enterprise Linux), for $*"
  pkg_install epel-release || { warn "could not enable EPEL (on RHEL itself: dnf install https://dl.fedoraproject.org/pub/epel/epel-release-latest-${OS_VERSION%%.*}.noarch.rpm)"; return 1; }
}

# apt: wait for the dpkg lock instead of failing (a fresh VM is often still running its own
# updates), never stop at a config-file prompt (keep local edits), never ask about restarts.
APT_ENV=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a)
APT_OPTS=(-o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

_APT_UPDATED=0   # set to 1 after adding a repository: forces the next refresh
_APT_FRESH=0     # refreshed in this module already (dry runs cannot use the stamp file)
pkg_refresh() {
  case "$PKG" in
    apt)
      # modules run in subshells, so share "already refreshed" state via a stamp file
      local stamp="/run/serverforge-apt-updated"
      if [[ $_APT_UPDATED -eq 1 ]]; then _APT_UPDATED=0; _APT_FRESH=0; rm -f "$stamp" 2>/dev/null || true; fi
      if [[ $_APT_FRESH -eq 0 && -z "$(find "$stamp" -mmin -10 2>/dev/null)" ]]; then
        run "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" update -qq
        [[ "$DRY_RUN" == "1" ]] || touch "$stamp" 2>/dev/null || true
      fi
      _APT_FRESH=1 ;;
    dnf|yum) run "$PKG" -q makecache ;;
    pacman)  run pacman -Sy --noconfirm ;;
    zypper)  run zypper -q refresh ;;
  esac
}

pkg_installed() {
  case "$PKG" in
    apt)     dpkg -s "$1" >/dev/null 2>&1 ;;
    dnf|yum|zypper) rpm -q "$1" >/dev/null 2>&1 ;;
    pacman)  pacman -Qi "$1" >/dev/null 2>&1 ;;
  esac
}

# pkg_install pkg...  : installs only the packages that are missing
pkg_install() {
  local missing=() p
  for p in "$@"; do
    pkg_installed "$p" || missing+=("$p")
  done
  [[ ${#missing[@]} -eq 0 ]] && return 0
  pkg_refresh
  log "installing: ${missing[*]}"
  case "$PKG" in
    apt)     run "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" install -y -qq --no-install-recommends "${missing[@]}" ;;
    dnf|yum) run "$PKG" install -y -q "${missing[@]}" ;;
    pacman)  run pacman -S --noconfirm --needed "${missing[@]}" ;;
    zypper)  run zypper -q install -y "${missing[@]}" ;;
  esac
}

# ---------- files ----------
BACKUP_DIR="${BACKUP_DIR:-/var/backups/serverforge}"

backup_file() {
  local f="$1"
  [[ -e "$f" ]] || return 0
  [[ "$DRY_RUN" == "1" ]] && return 0
  mkdir -p "$BACKUP_DIR"
  local dest
  dest="$BACKUP_DIR/$(echo "$f" | tr '/' '_').$(date +%Y%m%d-%H%M%S)"
  cp -a "$f" "$dest"
}

# write_file PATH [MODE] < content
# Writes stdin to PATH only if content differs. Returns 0 always; sets FILE_CHANGED=1/0.
FILE_CHANGED=0
write_file() {
  local path="$1" mode="${2:-0644}" tmp
  tmp="$(mktemp)"
  cat >"$tmp"
  if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    FILE_CHANGED=0
    sf_record "$path"
    return 0
  fi
  FILE_CHANGED=1
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '%s[dry-run]%s would write %s\n' "$C_DIM" "$C_RST" "$path"
    rm -f "$tmp"
    return 0
  fi
  backup_file "$path"
  mkdir -p "$(dirname "$path")"
  install -m "$mode" "$tmp" "$path"
  rm -f "$tmp"
  sf_record "$path"
  log "wrote $path"
}

# keep_config_copy CONFIG DEST : the config this server runs with, kept root-only at DEST (in the backups)
# The folder is created only when missing: "install -d -m" on an existing folder changes its mode, and
# 1.8.0 locked /etc/serverforge to 0700 that way (the dashboard could not read its config any more).
# Its contents keep their own 0700/0600 modes; the folder is 0755 again.
# decrypt_config FILE.age : the config, encrypted with age (so it can live in git), decrypted for this run into
# memory (/dev/shm, 0600; removed when the run ends); CONFIG_FILE then points at that copy. The identity (the
# secret key): SF_AGE_IDENTITY, else ~/.config/serverforge/age-identity.txt of the user running (root's).
decrypt_config() {
  local enc="$1" id="${SF_AGE_IDENTITY:-$HOME/.config/serverforge/age-identity.txt}" plain
  have age || die "$enc is encrypted (age): install age first (Debian/Ubuntu: apt install age)"
  [[ -r "$id" ]] || die "$enc is encrypted, and there is no age identity to open it: $id (or SF_AGE_IDENTITY)"
  plain="$(mktemp -p /dev/shm sf-config.XXXXXX 2>/dev/null || mktemp)" && chmod 600 "$plain"
  SF_PLAIN_CONFIG="$plain"
  [[ $JSON -eq 1 ]] || trap 'rm -f "${SF_PLAIN_CONFIG:-}"' EXIT
  age -d -i "$id" -o "$plain" "$enc" 2>/dev/null || { rm -f "$plain"; die "could not decrypt $enc with $id (another key?)"; }
  CONFIG_SHOWN="$enc"; CONFIG_FILE="$plain"
  log "config: $enc (decrypted in memory for this run)"
}

keep_config_copy() {
  local cfg="$1" dest="$2" dir="${2%/*}"
  [[ -d "$dir" ]] || install -d -m 0755 "$dir"
  [[ "${dir##*/}" != serverforge || "$(stat -c %a "$dir")" != 700 ]] || chmod 0755 "$dir"
  [[ "$(readlink -f "$cfg")" == "$(readlink -f "$dest" 2>/dev/null)" ]] && return 0
  cmp -s "$cfg" "$dest" 2>/dev/null && return 0
  install -m 0600 "$cfg" "$dest" || warn "could not keep a copy of the config in $dest"
  return 0
}

# ufw_delete_comment COMMENT : delete the ufw rules serverforge added with that comment
ufw_delete_comment() {
  have ufw || return 0
  local n
  for n in $(ufw status numbered 2>/dev/null | grep -F "# $1" | sed -n 's/^\[ *\([0-9]*\)\].*/\1/p' | sort -rn); do
    run ufw --force delete "$n"
  done
}

# qbit_port_forwarded : the tunnel qBittorrent is routed through (MEDIA_ROUTES) has the VPN provider
# forward a port (VPN_PORT_FORWARDING=on in its settings); prints that tunnel's name
qbit_port_forwarded() {
  local t
  t="$(sed -n 's/.*\bqbittorrent=\([a-z0-9-]*\).*/\1/p' <<<"${MEDIA_ROUTES:-}")"
  [[ -n "$t" && "$t" != direct ]] || return 1
  grep -qE '^[[:space:]]*VPN_PORT_FORWARDING=(on|yes|true)' "${TUNNELS_DIR:-/etc/serverforge/tunnels}/$t.env" 2>/dev/null || return 1
  printf '%s' "$t"
}

# ---------- the manifest of managed files (setup.sh --drift) ----------
# A real run under setup.sh (SF_MANIFEST, SF_RUN_ID set) records every file write_file leaves in place:
# path, sha256, module, run. --drift compares them with what is on disk now. Unit tests that source
# this file directly have no SF_MANIFEST and record nothing.
sf_record() {
  [[ -n "${SF_MANIFEST:-}" && "${DRY_RUN:-0}" != 1 && -f "$1" ]] || return 0
  local sum
  sum="$(sha256sum <"$1" 2>/dev/null)" || return 0
  ( umask 077
    { awk -F'\t' -v p="$1" '$1 != p' "$SF_MANIFEST" 2>/dev/null || true
      printf '%s\t%s\t%s\t%s\n' "$1" "${sum%% *}" "${CURRENT_MODULE:-?}" "${SF_RUN_ID:-}"
    } >"$SF_MANIFEST.tmp" && mv -f "$SF_MANIFEST.tmp" "$SF_MANIFEST" ) || true
}
# sf_manifest_prune MODULE : after MODULE succeeded, forget the files it did not write in this run
# (the config no longer asks for them, e.g. the 2FA drop-in after SSH_2FA=no)
sf_manifest_prune() {
  [[ -n "${SF_MANIFEST:-}" && -f "$SF_MANIFEST" && -n "${SF_RUN_ID:-}" ]] || return 0
  ( umask 077
    awk -F'\t' -v m="$1" -v r="$SF_RUN_ID" '!($3 == m && $4 != r)' "$SF_MANIFEST" >"$SF_MANIFEST.tmp" \
      && mv -f "$SF_MANIFEST.tmp" "$SF_MANIFEST" ) || true
}

# write_file_checked PATH MODE CHECK... < content
# Like write_file, but the new content is validated before it replaces anything: CHECK is a
# command in which {} stands for a temp copy of the new file. If the check fails, the current
# file stays in place, the validator's complaint is shown, and it returns 1.
write_file_checked() {
  local path="$1" mode="$2" tmp a cmd=()
  shift 2
  tmp="$(mktemp)"
  cat >"$tmp"
  if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then rm -f "$tmp"; FILE_CHANGED=0; return 0; fi
  if [[ "$DRY_RUN" != "1" ]]; then
    for a in "$@"; do cmd+=("${a//\{\}/$tmp}"); done
    if ! "${cmd[@]}" >"$tmp.log" 2>&1; then
      warn "the new $path failed validation, so the current one was kept. The check said:"
      tail -n 15 "$tmp.log" | sed 's/^/    /' >&2
      rm -f "$tmp" "$tmp.log"; FILE_CHANGED=0
      return 1
    fi
    rm -f "$tmp.log"
  fi
  write_file "$path" "$mode" <"$tmp"
  rm -f "$tmp"
}

# ensure_line FILE LINE : append LINE if not present (exact match)
ensure_line() {
  local f="$1" line="$2"
  [[ -f "$f" ]] && grep -qxF -- "$line" "$f" && return 0
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '%s[dry-run]%s append to %s: %s\n' "$C_DIM" "$C_RST" "$f" "$line"
    return 0
  fi
  backup_file "$f"
  printf '%s\n' "$line" >>"$f"
}

# ---------- services ----------
svc_enable_now() {
  have systemctl || { warn "systemctl not found; skipping service $1"; return 0; }
  run systemctl enable --now "$1"
}
svc_restart() {
  have systemctl || return 0
  run systemctl restart "$1"
}
svc_reload() {
  have systemctl || return 0
  run systemctl reload "$1" || run systemctl restart "$1"
}
svc_exists() {
  have systemctl && systemctl list-unit-files "$1.service" 2>/dev/null | grep -q "^$1.service"
}

# ---------- config helpers ----------
# cfg VAR DEFAULT : set VAR to DEFAULT if unset/empty
cfg() {
  local var="$1" def="$2"
  if [[ -z "${!var:-}" ]]; then
    printf -v "$var" '%s' "$def"
  fi
}

is_true() {
  case "${1:-}" in 1|true|TRUE|yes|YES|y|Y|on|ON) return 0 ;; *) return 1 ;; esac
}

# ---------- state / idempotency markers ----------
STATE_DIR="${STATE_DIR:-/var/lib/serverforge}"
mark_done() { [[ "$DRY_RUN" == "1" ]] && return 0; mkdir -p "$STATE_DIR"; date -Is >"$STATE_DIR/$1.done"; }
is_done()   { [[ -f "$STATE_DIR/$1.done" ]]; }

# ---------- misc ----------
confirm() {
  [[ "${ASSUME_YES:-0}" == "1" ]] && return 0
  local ans
  read -r -p "$1 [y/N] " ans </dev/tty || return 1
  [[ "$ans" =~ ^[Yy]$ ]]
}

# Look up the primary non-loopback interface
primary_iface() { { ip -o -4 route show to default 2>/dev/null || true; } | awk '{print $5; exit}'; }

# ---------- manual-steps notes (see lib/steps.sh) ----------
STEPS_DIR="${STEPS_DIR:-$STATE_DIR/steps}"

# primary IPv4 address of this server (what other machines would connect to)
server_ip() {
  local ip
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')" || true
  printf '%s' "${ip:-<server-ip>}"
}

# tunnel_cmd PORT... : ssh command that forwards localhost-only web UIs to your own computer
tunnel_cmd() {
  local p args=""
  for p in "$@"; do args+=" -L ${p}:127.0.0.1:${p}"; done
  printf 'ssh -N%s -p %s %s@%s' "$args" "${SSH_PORT:-22}" "${ADMIN_USER:-admin}" "$(server_ip)"
}

# step_note TITLE < body : record the manual steps still needed for the current module
step_note() {
  [[ "$DRY_RUN" == "1" ]] && { cat >/dev/null; return 0; }
  mkdir -p "$STEPS_DIR"
  { printf '== %s ==\n' "$1"; cat; printf '\n'; } >"$STEPS_DIR/${CURRENT_MODULE:-misc}.txt"
}

# step_clear : nothing left to do for the current module
step_clear() { [[ "$DRY_RUN" == "1" ]] || rm -f "$STEPS_DIR/${CURRENT_MODULE:-misc}.txt"; return 0; }

# ---------- Caddy sites (used by dashboard, cloud, photos) ----------

# caddy_site NAME [MODE] < site-block : publish /etc/caddy/conf.d/NAME.caddy, validate, reload.
# MODE 0640 makes it readable by Caddy only (for snippets holding a shared secret).
# If Caddy rejects the result, the previous snippet is put back and it returns 1.
caddy_site() {
  local cdir="${CADDY_DIR:-/etc/caddy}"
  local name="$1" mode="${2:-0644}" f="$cdir/conf.d/$1.caddy" content prev="" had=0
  content="$(cat)"
  if ! have caddy; then
    if [[ "$DRY_RUN" == "1" ]]; then log "[dry-run] would publish the $name site through Caddy"; return 0; fi
    warn "Caddy is not installed: add 'caddy' to MODULES to publish $name over HTTPS"
    return 0
  fi
  run install -d -m 0755 "$cdir/conf.d"
  if [[ -f "$cdir/Caddyfile" ]] && ! grep -q "import $cdir/conf.d" "$cdir/Caddyfile"; then
    ensure_line "$cdir/Caddyfile" "import $cdir/conf.d/*.caddy"
  fi
  if [[ -f "$f" && "$DRY_RUN" != "1" ]]; then prev="$(cat "$f")"; had=1; fi
  write_file "$f" "$mode" <<<"$content"
  [[ "$FILE_CHANGED" -eq 1 && "$DRY_RUN" != "1" ]] || return 0
  if [[ "$mode" == "0640" ]] && getent group caddy >/dev/null 2>&1; then chown root:caddy "$f"; fi
  if caddy validate --config "$cdir/Caddyfile" >/dev/null 2>&1; then
    svc_reload caddy
    return 0
  fi
  warn "Caddy rejected the $name site, so it was taken out again (see: caddy validate --config $cdir/Caddyfile)"
  if [[ $had -eq 1 ]]; then printf '%s\n' "$prev" >"$f"; else rm -f "$f"; fi
  return 1
}

# caddy_site_remove NAME : take a site serverforge published out of Caddy again
caddy_site_remove() {
  local f="${CADDY_DIR:-/etc/caddy}/conf.d/$1.caddy"
  [[ -f "$f" ]] && grep -q "managed by serverforge" "$f" || return 0
  log "removing the $1 site from Caddy"
  run rm -f "$f"
  if [[ "$DRY_RUN" != "1" ]] && have caddy; then svc_reload caddy || true; fi
  return 0
}

# ---------- backup registry (read by the backup script on every run, see modules/backup.sh) ----------

# backup_paths NAME PATH... : back these up too (one file per module, rewritten each run)
backup_paths() {
  local reg="${SF_BACKUP_D:-/etc/serverforge/backup.d}" name="$1"; shift
  run install -d -m 0700 "$reg"
  write_file "$reg/$name.paths" 0600 < <(printf '%s\n' "$@")
}
# backup_excludes NAME PATTERN... : restic exclude patterns (live database files, rebuildable caches)
backup_excludes() {
  local reg="${SF_BACKUP_D:-/etc/serverforge/backup.d}" name="$1"; shift
  run install -d -m 0700 "$reg"
  write_file "$reg/$name.exclude" 0600 < <(printf '%s\n' "$@")
}
# backup_hook NAME < script : runs before every backup (e.g. a consistent database dump)
backup_hook() {
  local reg="${SF_BACKUP_D:-/etc/serverforge/backup.d}"
  run install -d -m 0700 "$reg"
  write_file "$reg/$1.sh" 0700
}

# ---------- HTTP APIs ----------

# http_req METHOD URL [HEADER_FILE] [JSON_BODY] : prints the response body; non-2xx -> warning, return 1.
# Secrets never reach a command line: headers come from a 0600 file, the body through stdin.
http_req() {
  local method="$1" url="$2" hdr="${3:-}" data="${4:-}" out code args
  out="$(mktemp)"
  args=(-sS -o "$out" -w '%{http_code}' --max-time 60 -X "$method" -H 'Content-Type: application/json' -H 'Accept: application/json')
  if [[ -n "$hdr" ]]; then args+=(-H "@$hdr"); fi
  if [[ -n "$data" ]]; then
    code="$(printf '%s' "$data" | curl "${args[@]}" --data-binary @- "$url" || true)"
  else
    code="$(curl "${args[@]}" "$url" </dev/null || true)"
  fi
  if [[ "$code" =~ ^2 ]]; then cat "$out"; rm -f "$out"; return 0; fi
  warn "$method ${url%%\?*} -> HTTP ${code:-000}: $(head -c 300 "$out" | tr '\n' ' ')"
  rm -f "$out"
  return 1
}

# wait_http URL [TRIES] [SLEEP] : until something answers 2xx/3xx/4xx at URL
wait_http() {
  local i
  for ((i = 0; i < ${2:-60}; i++)); do
    curl -s -o /dev/null --max-time 3 "$1" && return 0
    sleep "${3:-2}"
  done
  return 1
}

# publish_ip BIND : the address a service's port is published on. 127.0.0.1 (default: reach it with
# an SSH tunnel, a VPN or Caddy), "lan" (this server's private LAN address only), or an explicit IP.
# Never 0.0.0.0: Docker's published ports go around the firewall.
publish_ip() {
  case "${1:-127.0.0.1}" in
    ""|127.0.0.1|localhost) echo 127.0.0.1 ;;
    lan)
      local ip
      ip="$(server_ip)"
      ipv4_is_private "$ip" || die "'lan' was asked for, but this server has no private LAN address (it has: $ip)"
      echo "$ip" ;;
    0.0.0.0|::|"[::]") die "binding to all addresses would put the service on the internet (Docker bypasses the firewall); use 127.0.0.1, lan or a specific IP" ;;
    *) [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "not an IPv4 address: $1"; echo "$1" ;;
  esac
}

# ---------- small utilities shared by newer modules ----------

# gen_secret [BYTES] : random hex string (default 12 bytes = 24 chars)
gen_secret() { head -c "${1:-12}" /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# trim STRING : strip leading/trailing whitespace (pure bash; xargs chokes on quotes)
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

# valid_hostname NAME : RFC 1123 host or domain name
valid_hostname() {
  [[ ${#1} -le 253 && "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

# ipv4_is_private A.B.C.D : RFC 1918 address (a LAN, not the internet)
ipv4_is_private() {
  local IFS=. a b c d
  read -r a b c d <<<"$1"
  [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ ]] || return 1
  (( a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) ))
}

# cidr_network 192.168.1.10/24 -> 192.168.1.0/24
cidr_network() {
  local ip="${1%/*}" bits="${1#*/}" IFS=. a b c d n mask
  read -r a b c d <<<"$ip"
  n=$(( (a << 24) | (b << 16) | (c << 8) | d ))
  mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
  n=$(( n & mask ))
  printf '%d.%d.%d.%d/%d' $(( (n >> 24) & 255 )) $(( (n >> 16) & 255 )) $(( (n >> 8) & 255 )) $(( n & 255 )) "$bits"
}

# lan_cidr : the private LAN this server sits on (e.g. 192.168.1.0/24), or nothing on a public-IP host
lan_cidr() {
  local iface cidr
  iface="$(primary_iface)" || true
  [[ -n "$iface" ]] || return 0
  cidr="$(ip -4 -o addr show dev "$iface" scope global 2>/dev/null | awk '{print $4; exit}')" || true
  [[ "$cidr" == */* ]] || return 0
  ipv4_is_private "${cidr%/*}" || return 0
  cidr_network "$cidr"
}

# lan_cidr6 : the IPv6 networks of the primary interface (ULA/global prefixes), space separated
lan_cidr6() {
  local iface a
  iface="$(primary_iface)" || true
  [[ -n "$iface" ]] && have python3 || return 0
  for a in $( { ip -6 -o addr show dev "$iface" scope global 2>/dev/null || true; } | awk '{print $4}'); do
    python3 -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network, end=" ")' "$a" 2>/dev/null || true
  done
  return 0
}

# public_ipv4 : this network's address as the internet sees it (asks Cloudflare's trace endpoint)
public_ipv4() {
  local ip
  ip="$(curl -fsS --max-time 6 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p')" || ip=""
  if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then printf '%s' "$ip"; fi
  return 0
}

# user_has_password USER : the account has a usable password (set, not locked or disabled).
# Reads the shadow hash itself: `passwd -S` prints "P" on Debian but "PS" on RHEL.
user_has_password() {
  local h
  h="$(getent shadow "$1" 2>/dev/null | cut -d: -f2)" || h=""
  [[ -n "$h" && "$h" != \!* && "$h" != \** ]]
}

# ufw_active : ufw is installed and enforcing
ufw_active() { have ufw && ufw status 2>/dev/null | grep -q "^Status: active"; }

# tcp_listening PORT : something listens on that TCP port (IPv4 or IPv6), no ss/netstat needed
tcp_listening() {
  local hex f files=()
  hex="$(printf ':%04X' "$1")"
  for f in /proc/net/tcp /proc/net/tcp6; do [[ -r "$f" ]] && files+=("$f"); done
  [[ ${#files[@]} -gt 0 ]] || return 1
  awk -v p="$hex" '$4 == "0A" && substr($2, length($2) - 4) == p { f = 1 } END { exit !f }' "${files[@]}"
}

# is_interactive : a human can answer prompts (no -y, not a dry run, a terminal is available)
is_interactive() {
  [[ "${ASSUME_YES:-0}" != "1" && "${NONINTERACTIVE:-0}" != "1" && "$DRY_RUN" != "1" ]] || return 1
  ( : </dev/tty ) 2>/dev/null
}

# ask_secret PROMPT : read a hidden value from the terminal
ask_secret() { local a=""; read -r -s -p "$1: " a </dev/tty || true; echo >/dev/tty; printf '%s' "$a"; }
# ask_line PROMPT : read a visible value from the terminal
ask_line()   { local a=""; read -r -p "$1: " a </dev/tty || true; printf '%s' "$a"; }
