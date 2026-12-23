#!/usr/bin/env bash
# raid: create an mdadm array, filesystem and mount. DESTRUCTIVE - guarded by explicit opt-in.
# shellcheck shell=bash

module_raid() {
  cfg RAID_LEVEL "1"
  cfg RAID_DEVICES ""
  cfg RAID_NAME "md0"
  cfg RAID_MOUNT "/srv/storage"
  cfg RAID_FS "ext4"
  cfg RAID_I_UNDERSTAND_DATA_LOSS "no"

  [[ -n "$RAID_DEVICES" ]] || die "RAID_DEVICES is empty; set e.g. RAID_DEVICES=\"/dev/sdb /dev/sdc\""

  pkg_install mdadm
  [[ "$PKG" == "apt" ]] && pkg_install xfsprogs btrfs-progs || true

  local md="/dev/$RAID_NAME"

  # idempotency: already assembled -> only make sure mount/fstab are right
  if [[ -e "$md" ]] && mdadm --detail "$md" >/dev/null 2>&1; then
    log "$md already exists; skipping creation"
  else
    # ---- safety checks ----
    local n=0 d
    for d in $RAID_DEVICES; do
      [[ -b "$d" ]] || die "not a block device: $d"
      if findmnt -rn -S "$d" >/dev/null 2>&1 || lsblk -nr -o MOUNTPOINT "$d" 2>/dev/null | grep -q .; then
        die "$d (or a partition on it) is mounted; refusing to touch it"
      fi
      # refuse the disk that holds the root filesystem
      # (-v drops btrfs's [/subvolume] suffix; ZFS or other non-block roots simply give no parent)
      local rootdev
      rootdev="$(lsblk -nro PKNAME "$(findmnt -nvo SOURCE / || true)" 2>/dev/null | head -n1)" || rootdev=""
      [[ -n "$rootdev" && "$d" == "/dev/$rootdev" ]] && die "$d holds the root filesystem; refusing"
      n=$((n + 1))
    done
    case "$RAID_LEVEL" in
      0|1) [[ $n -ge 2 ]] || die "RAID$RAID_LEVEL needs at least 2 devices" ;;
      5)   [[ $n -ge 3 ]] || die "RAID5 needs at least 3 devices" ;;
      6|10) [[ $n -ge 4 ]] || die "RAID$RAID_LEVEL needs at least 4 devices" ;;
      *)   die "unsupported RAID_LEVEL: $RAID_LEVEL" ;;
    esac

    # existing signatures = existing data; make the human decide
    for d in $RAID_DEVICES; do
      if [[ -n "$(wipefs -n "$d" 2>/dev/null | tail -n +2)" ]]; then
        warn "$d has existing filesystem/RAID signatures:"
        wipefs -n "$d" || true
      fi
    done

    if ! is_true "$RAID_I_UNDERSTAND_DATA_LOSS"; then
      die "this will DESTROY all data on: $RAID_DEVICES. Set RAID_I_UNDERSTAND_DATA_LOSS=yes to proceed."
    fi
    if [[ "$DRY_RUN" != "1" ]]; then
      printf '\n  About to create RAID%s on: %s\n  ALL EXISTING DATA ON THESE DISKS WILL BE LOST.\n\n' "$RAID_LEVEL" "$RAID_DEVICES"
      confirm "Really continue?" || die "aborted by user"
    fi

    # shellcheck disable=SC2086
    run mdadm --create "$md" --level="$RAID_LEVEL" --raid-devices="$n" --run $RAID_DEVICES
    # shellcheck disable=SC2086
    [[ "$DRY_RUN" == "1" ]] || udevadm settle || true
  fi

  # filesystem (only if the array has none)
  if [[ "$DRY_RUN" != "1" ]] && [[ -z "$(blkid -o value -s TYPE "$md" 2>/dev/null)" ]]; then
    log "creating $RAID_FS filesystem on $md"
    case "$RAID_FS" in
      ext4)  mkfs.ext4 -q -L "$RAID_NAME" "$md" ;;
      xfs)   mkfs.xfs -q -L "$RAID_NAME" "$md" ;;
      btrfs) mkfs.btrfs -q -L "$RAID_NAME" "$md" ;;
      *) die "unsupported RAID_FS: $RAID_FS" ;;
    esac
  fi

  run mkdir -p "$RAID_MOUNT"

  if [[ "$DRY_RUN" != "1" ]]; then
    local uuid pass=2
    uuid="$(blkid -o value -s UUID "$md")"
    [[ -n "$uuid" ]] || die "no filesystem UUID on $md; not touching /etc/fstab"
    [[ "$RAID_FS" == "ext4" ]] || pass=0   # fsck at boot only makes sense for ext4
    if ! grep -qE "^UUID=${uuid}[[:space:]]" /etc/fstab; then
      if grep -qE "^[^#]*[[:space:]]${RAID_MOUNT}[[:space:]]" /etc/fstab; then
        die "/etc/fstab already mounts something else on $RAID_MOUNT; fix that first"
      fi
      ensure_line /etc/fstab "UUID=$uuid $RAID_MOUNT $RAID_FS defaults,nofail 0 $pass"
      have systemctl && systemctl daemon-reload
    fi
    mountpoint -q "$RAID_MOUNT" || mount "$RAID_MOUNT"

    # persist the array definition (by UUID) so it assembles as $md on boot, not as md127
    local conf="/etc/mdadm/mdadm.conf" arr_uuid
    [[ -d /etc/mdadm ]] || conf="/etc/mdadm.conf"
    arr_uuid="$(mdadm --detail --brief "$md" | grep -o 'UUID=[^ ]*' | head -n1)"
    if [[ -n "$arr_uuid" ]] && ! grep -qF "$arr_uuid" "$conf" 2>/dev/null; then
      mdadm --detail --brief "$md" >>"$conf"
      if have update-initramfs; then update-initramfs -u >/dev/null 2>&1 || warn "update-initramfs failed"; fi
      if have dracut; then dracut -f >/dev/null 2>&1 || warn "dracut failed"; fi
    fi

    # monthly consistency check is installed by Debian's mdadm package; make sure mail is not required
    ok "array $md mounted at $RAID_MOUNT"
    cat /proc/mdstat || true
  fi

  # disk health monitoring
  pkg_install smartmontools || true
  if have systemctl; then
    svc_enable_now smartmontools 2>/dev/null || svc_enable_now smartd 2>/dev/null || true
  fi
  return 0
}
