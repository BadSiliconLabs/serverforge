#!/usr/bin/env bash
# shellcheck shell=bash
# setup.sh --rebuild REPOSITORY: a new machine from a dead one's backups (restic) and its config.
#
# Restores, from the latest snapshot (SNAPSHOT=<id> for another one):
#   /etc/serverforge   settings, generated passwords, the config the old server last ran with
#   /etc/restic        how to reach the backups (so the new server keeps backing up to the same place)
#   /etc/wireguard     the VPN keys (phones and laptops keep working)
#   /etc/ssh/ssh_host_* the host keys (no "host key changed" warning for everyone who connects)
#   every path a module registered for backup (/etc/serverforge/backup.d/*.paths: app data)
#   /home
# Never all of /etc: fstab, machine-id, network and the packages' files belong to the new machine.
# Then the config goes next to setup.sh, with the disk-erasing switches turned off (disk names differ
# on new hardware), and it stops: dry run, check, then run. Nothing is started here.
#
# The password comes from RESTIC_PASSWORD_FILE or is asked for (never an argument). Cloud credentials
# (S3, B2 ...) go in the environment as restic wants them. SF_REBUILD_TARGET (tests) restores
# somewhere else than /.

rebuild_main() {
  local repo="$1" target="${SF_REBUILD_TARGET:-/}" snap="${SNAPSHOT:-latest}" pwfile="" tmp
  [[ -n "$repo" ]] || die "usage: setup.sh --rebuild REPOSITORY   (e.g. sftp:backup@nas:/restic, /mnt/usb/restic, s3:...)"
  [[ -n "${SF_TEST_NOROOT:-}" ]] || require_root
  have restic || pkg_install restic || die "restic is needed (apt install restic)"
  tmp="$(mktemp -d)"; chmod 700 "$tmp"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  if [[ -n "${RESTIC_PASSWORD_FILE:-}" ]]; then
    [[ -r "$RESTIC_PASSWORD_FILE" ]] || die "cannot read RESTIC_PASSWORD_FILE=$RESTIC_PASSWORD_FILE"
    pwfile="$RESTIC_PASSWORD_FILE"
  else
    [[ -t 0 ]] || die "no terminal to ask for the restic password: set RESTIC_PASSWORD_FILE to a file holding it"
    local pw; read -r -s -p "restic password of $repo (the one you saved when the old server was set up): " pw </dev/tty; echo >&2
    ( umask 077; printf '%s\n' "$pw" >"$tmp/pw" ); pw=""; pwfile="$tmp/pw"
  fi
  export RESTIC_REPOSITORY="$repo" RESTIC_PASSWORD_FILE="$pwfile"

  log "looking at $repo"
  local snaps
  snaps="$(restic snapshots --json 2>"$tmp/err")" || die "cannot open the backups: $(tail -n 2 "$tmp/err" | tr '\n' ' ')"
  local sid host when
  if [[ "$snap" == latest ]]; then
    sid="$(jq -r 'sort_by(.time) | last | .short_id // empty' <<<"$snaps")"
  else
    sid="$(jq -r --arg s "$snap" '.[] | select(.short_id == $s or .id == $s) | .short_id' <<<"$snaps" | head -n 1)"
  fi
  [[ -n "$sid" ]] || die "no snapshot ${snap/latest/at all} in $repo"
  host="$(jq -r --arg s "$sid" '.[] | select(.short_id == $s) | .hostname' <<<"$snaps")"
  when="$(jq -r --arg s "$sid" '.[] | select(.short_id == $s) | .time[0:16]' <<<"$snaps" | tr T ' ')"
  log "snapshot $sid of $host, $when"

  # 1. serverforge's own settings first: they say which app data there is
  local base=(/etc/serverforge /etc/restic /etc/wireguard /home)
  local inc=() p
  for p in "${base[@]}"; do inc+=(--include "$p"); done
  inc+=(--include '/etc/ssh/ssh_host_*')
  restic restore "$sid" --target "$target" "${inc[@]}" >"$tmp/r1" 2>&1 || { tail -n 5 "$tmp/r1" >&2; die "restoring the settings failed"; }
  local t="${target%/}"
  [[ -s "$t/etc/serverforge/config.env" ]] || warn "the backup holds no /etc/serverforge/config.env (it was made before 1.8.0): write config.env by hand"

  # 2. the app data the modules registered
  local data=()
  if compgen -G "$t/etc/serverforge/backup.d/*.paths" >/dev/null; then
    mapfile -t data < <(cat "$t"/etc/serverforge/backup.d/*.paths | grep -E '^/' | sort -u)
  fi
  if [[ ${#data[@]} -gt 0 ]]; then
    inc=(); for p in "${data[@]}"; do inc+=(--include "$p"); done
    log "restoring the app data: ${data[*]}"
    restic restore "$sid" --target "$target" "${inc[@]}" >"$tmp/r2" 2>&1 || { tail -n 5 "$tmp/r2" >&2; die "restoring the app data failed"; }
  fi

  # 3. the config, made safe for new hardware
  local cfgout="${SF_REBUILD_CONFIG:-$FORGE_DIR/config.env}"
  if [[ -s "$t/etc/serverforge/config.env" ]]; then
    if [[ -e "$cfgout" ]] && ! cmp -s "$cfgout" "$t/etc/serverforge/config.env"; then
      cfgout="$cfgout.rebuilt"; warn "a different config.env is already here: the old server's goes to $cfgout"
    fi
    ( umask 077
      sed -E -e 's/^([[:space:]]*RAID_I_UNDERSTAND_DATA_LOSS=).*/\1"no"   # rebuild: check RAID_DEVICES on this machine first/' \
             -e 's/^([[:space:]]*POOL_FORMAT=).*/\1"no"   # rebuild: check POOL_DISKS on this machine first/' \
             "$t/etc/serverforge/config.env" >"$cfgout" )
    chmod 600 "$cfgout"
    ok "config of $host restored to $cfgout (disk-erasing switches off)"
  fi
  ok "restored from snapshot $sid ($host, $when): settings, passwords, VPN and SSH host keys, ${#data[@]} app data path(s), /home"
  echo >&2
  echo "Next (nothing has been started yet):" >&2
  echo "  1. check $cfgout: disks (RAID_DEVICES, POOL_DISKS), addresses and names may differ on this machine" >&2
  echo "  2. sudo $0 -c $cfgout -n        # what the run would do" >&2
  echo "  3. sudo $0 -c $cfgout -y        # the apps start on their restored data" >&2
  return 0
}
