#!/usr/bin/env bash
# pool: disks of any size pooled into one folder (mergerfs), protected by SnapRAID parity: the usual media-server storage, instead of RAID.
# shellcheck shell=bash
#
#   - each data disk is mounted on its own (/mnt/sf-data1, 2, ...) and mergerfs shows them as one
#     folder (POOL_MOUNT); a new file goes to the disk with the most free space, and a full disk moves
#     writes elsewhere. A dead disk loses only its own files, and SnapRAID can rebuild them;
#   - SnapRAID: parity on POOL_PARITY (each parity disk at least as big as the largest data disk),
#     synced every night, scrubbed weekly. If an unusual number of files disappeared since the last
#     sync (a dead disk, a mistake), the sync is held back and you are told, so the loss is not written
#     into the parity;
#   - safety: a disk with a filesystem is used as it is (its data stays); a blank disk is formatted
#     only with POOL_FORMAT=yes; the system disk and disks mounted elsewhere are refused. Disks are
#     named by filesystem UUID in fstab, with nofail, so a missing disk does not stop the boot;
#   - POOL_SPINDOWN="20": the pool's spinning disks (data and parity, never the system disk, never an SSD)
#     spin down after 20 idle minutes (hd-idle); SnapRAID's nightly sync, a library scan or a file being
#     read wakes them. Name them as /dev/disk/by-id/... in POOL_DISKS: sdX names can change at boot.
# POOL_FSTAB / POOL_ETC / POOL_SYS (tests) move fstab, the settings and /sys.

_pool_dev() { readlink -f "$1" 2>/dev/null; }

# _pool_spindown : hd-idle for the pool's spinning disks (POOL_SPINDOWN minutes), or off again
_pool_spindown() {
  local f="${POOL_ETC:-/etc}/default/hd-idle" opts="-i 0" d dev secs list=""
  if [[ "$POOL_SPINDOWN" == no || "$POOL_SPINDOWN" == 0 ]]; then
    if [[ -f "$f" ]] && grep -q "managed by serverforge" "$f"; then
      write_file "$f" 0644 <<'EOF'
# managed by serverforge (pool): POOL_SPINDOWN is off
START_HD_IDLE=false
EOF
      [[ -z "${POOL_UNITS:-}" ]] && have systemctl && { run systemctl disable --now --quiet hd-idle 2>/dev/null || true; }
    fi
    return 0
  fi
  secs=$((POOL_SPINDOWN * 60))
  for d in $POOL_DISKS $POOL_PARITY; do
    dev="$(_pool_dev "$d")"; dev="${dev##*/}"
    if [[ "$(cat "${POOL_SYS:-/sys}/block/$dev/queue/rotational" 2>/dev/null)" == 0 ]]; then
      log "spindown: $d is an SSD: left alone"; continue
    fi
    [[ "$d" == /dev/disk/by-* ]] || warn "spindown: $d is an sdX name, which can change at boot: name it /dev/disk/by-id/... in the config"
    opts+=" -a $d -i $secs"; list+=" ${d##*/}"
  done
  [[ -n "$list" ]] || { log "spindown: no spinning disks in the pool"; return 0; }
  pkg_install hd-idle || { warn "hd-idle is not available here: no spindown"; return 0; }
  write_file "$f" 0644 <<EOF
# managed by serverforge (pool): the pool's spinning disks spin down after $POOL_SPINDOWN idle minutes
START_HD_IDLE=true
HD_IDLE_OPTS="$opts"
EOF
  if [[ -z "${POOL_UNITS:-}" ]] && have systemctl; then
    if [[ "$FILE_CHANGED" -eq 1 ]]; then run systemctl enable --quiet hd-idle; run systemctl restart hd-idle; fi
  fi
  log "spindown after $POOL_SPINDOWN idle minutes:$list"
}
_pool_isblock() { [[ -b "$1" ]]; }

module_pool() {
  cfg POOL_DISKS ""
  cfg POOL_PARITY ""
  cfg POOL_MOUNT "/srv/storage"
  cfg POOL_FS "ext4"
  cfg POOL_FORMAT "no"
  cfg POOL_SYNC_TIME "03:30"
  cfg POOL_DELETE_LIMIT "50"
  cfg POOL_MINFREE "20G"
  cfg POOL_SPINDOWN "no"        # minutes idle before the pool's spinning disks spin down; no = never
  local fstab="${POOL_FSTAB:-/etc/fstab}" etc="${POOL_ETC:-/etc}" sd="${POOL_UNITS:-/etc/systemd/system}"
  [[ -n "$POOL_DISKS" ]] || die "POOL_DISKS is empty: list the data disks, e.g. POOL_DISKS=\"/dev/disk/by-id/ata-WDC_1 /dev/disk/by-id/ata-WDC_2\""
  [[ "$POOL_FS" =~ ^(ext4|xfs)$ ]] || die "POOL_FS must be ext4 or xfs"
  [[ "$POOL_SYNC_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "POOL_SYNC_TIME must look like 03:30"
  [[ "$POOL_DELETE_LIMIT" =~ ^[0-9]+$ ]] || die "POOL_DELETE_LIMIT must be a number of files"
  [[ "$POOL_SPINDOWN" =~ ^(no|0|[1-9][0-9]{0,3})$ ]] || die "POOL_SPINDOWN must be a number of minutes (e.g. 20) or no"

  pkg_install mergerfs || die "mergerfs is not available on this system"
  if [[ -n "$POOL_PARITY" ]]; then pkg_install snapraid || die "snapraid is not available (Debian/Ubuntu: main/universe)"; fi
  [[ "$POOL_FS" == xfs ]] && { pkg_install xfsprogs || true; }

  # the disk the system runs from, never part of the pool
  local rootdisk
  rootdisk="$(lsblk -nro PKNAME "$(findmnt -nvo SOURCE / 2>/dev/null)" 2>/dev/null | head -n1)" || rootdisk=""

  # _pool_disk ROLE N DISK : check, format if allowed, mount by UUID; prints the mount point
  _pool_disk() {
    local role="$1" n="$2" disk="$3" dev fstype uuid mnt="/mnt/sf-$1$2" where
    dev="$(_pool_dev "$disk")"
    _pool_isblock "$dev" || die "$disk is not a disk on this machine"
    [[ -n "$rootdisk" && ( "${dev##*/}" == "$rootdisk" || "${dev##*/}" == "$rootdisk"[0-9p]* ) ]] && die "$disk is the system disk: refusing"
    where="$(findmnt -rno TARGET -S "$dev" 2>/dev/null | head -n1)" || where=""
    [[ -z "$where" || "$where" == "$mnt" ]] || die "$disk is mounted at $where: refusing (unmount it, or leave it out of the pool)"
    fstype="$(blkid -o value -s TYPE "$dev" 2>/dev/null)" || fstype=""
    if [[ -z "$fstype" ]]; then
      if lsblk -nro NAME "$dev" 2>/dev/null | sed -n '2p' | grep -q .; then die "$disk has partitions but no filesystem on the disk itself: give the partition instead"; fi
      is_true "$POOL_FORMAT" || die "$disk is blank (no filesystem). POOL_FORMAT=yes formats blank disks (only those); disks with a filesystem are used as they are"
      log "formatting blank disk $disk as $POOL_FS (label sf-$role$n)"
      if [[ "$POOL_FS" == ext4 ]]; then run mkfs.ext4 -q -m 0 -L "sf-$role$n" "$dev"; else run mkfs.xfs -q -L "sf-$role$n" "$dev"; fi
      fstype="$POOL_FS"
    else
      log "$disk already has a $fstype filesystem: used as it is, nothing erased"
    fi
    uuid="$(blkid -o value -s UUID "$dev" 2>/dev/null)" || uuid=""
    [[ -n "$uuid" || "$DRY_RUN" == 1 ]] || die "no filesystem UUID on $disk"
    run mkdir -p "$mnt"
    FSTAB_LINES+="UUID=${uuid:-<new>} $mnt $fstype defaults,nofail,noatime 0 2
"
    MOUNTS+=("$mnt")
  }

  local FSTAB_LINES="" d n=0 data=() parity=()
  local -a MOUNTS=()
  for d in $POOL_DISKS; do n=$((n + 1)); _pool_disk data "$n" "$d"; data+=("/mnt/sf-data$n"); done
  n=0
  for d in $POOL_PARITY; do n=$((n + 1)); _pool_disk parity "$n" "$d"; parity+=("/mnt/sf-parity$n"); done
  (( ${#parity[@]} <= 6 )) || die "SnapRAID takes at most 6 parity disks"

  # ---- fstab: our block, rewritten as a whole between markers (the rest of the file is left alone)
  local branches mergerfs_line block new
  branches="$(IFS=:; echo "${data[*]}")"
  mergerfs_line="$branches $POOL_MOUNT fuse.mergerfs allow_other,use_ino,cache.files=off,dropcacheonclose=true,category.create=mfs,moveonenospc=true,minfreespace=$POOL_MINFREE,fsname=sfpool 0 0"
  block="# >>> serverforge pool (managed: rewritten on every run)
${FSTAB_LINES}${mergerfs_line}
# <<< serverforge pool"
  new="$(awk '/^# >>> serverforge pool/ {skip = 1; next} /^# <<< serverforge pool/ {skip = 0; next} !skip' "$fstab" 2>/dev/null)"
  write_file_checked "$fstab" 0644 true <<<"${new}
${block}"
  local fstab_changed=$FILE_CHANGED
  run mkdir -p "$POOL_MOUNT"
  if [[ "$DRY_RUN" != 1 && -z "${POOL_FSTAB:-}" ]]; then
    have systemctl && systemctl daemon-reload
    local m
    for m in "${MOUNTS[@]}"; do findmnt -rn "$m" >/dev/null || mount "$m" || die "could not mount $m"; done
    if [[ $fstab_changed -eq 1 ]] && findmnt -rn "$POOL_MOUNT" >/dev/null; then umount "$POOL_MOUNT" || warn "$POOL_MOUNT is busy: the new pool layout applies after a reboot"; fi
    findmnt -rn "$POOL_MOUNT" >/dev/null || mount "$POOL_MOUNT" || die "could not mount the pool at $POOL_MOUNT"
  fi

  # ---- SnapRAID
  if [[ ${#parity[@]} -gt 0 ]]; then
    local conf="# managed by serverforge (pool): rewritten on every run
" i=0 p
    for p in "${parity[@]}"; do
      i=$((i + 1))
      if [[ $i -eq 1 ]]; then conf+="parity $p/snapraid.parity
"; else conf+="$i-parity $p/snapraid.$i-parity
"; fi
    done
    conf+="content /var/lib/snapraid/snapraid.content
"
    for d in "${data[@]}"; do conf+="content $d/.snapraid.content
"; done
    i=0
    for d in "${data[@]}"; do i=$((i + 1)); conf+="data d$i $d/
"; done
    conf+="exclude *.unrecoverable
exclude /lost+found/
exclude /tmp/
exclude .snapraid.content*
exclude /media/downloads/incomplete/
exclude /downloads/incomplete/
exclude *.part
exclude *.!qB
"
    run install -d -m 0755 "${POOL_STATE:-/var/lib/snapraid}"
    write_file "$etc/snapraid.conf" 0644 <<<"$conf"
    write_file "$etc/serverforge/pool.env" 0644 <<EOF
# managed by serverforge (pool)
DELETE_LIMIT=$POOL_DELETE_LIMIT
EOF
    write_file "${POOL_SBIN:-/usr/local/sbin}/sf-snapraid" 0755 <"$FORGE_DIR/pool/sf-snapraid"
    local changed=0
    write_file "$sd/sf-snapraid.service" 0644 <<'EOF'
# managed by serverforge (pool)
[Unit]
Description=serverforge: SnapRAID sync (and weekly scrub)
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sf-snapraid
Nice=19
IOSchedulingClass=idle
EOF
    [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
    write_file "$sd/sf-snapraid.timer" 0644 <<EOF
# managed by serverforge (pool)
[Unit]
Description=serverforge: SnapRAID every night at $POOL_SYNC_TIME

[Timer]
OnCalendar=*-*-* $POOL_SYNC_TIME
Persistent=true

[Install]
WantedBy=timers.target
EOF
    [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
    if [[ -z "${POOL_UNITS:-}" ]] && have systemctl; then
      [[ $changed -eq 1 ]] && run systemctl daemon-reload
      run systemctl enable --now --quiet sf-snapraid.timer
    fi
  fi
  _pool_spindown
  ok "pool: ${#data[@]} data disk(s) at $POOL_MOUNT${parity:+, ${#parity[@]} parity disk(s) (SnapRAID at $POOL_SYNC_TIME)}"
  return 0
}
