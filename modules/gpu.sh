#!/usr/bin/env bash
# gpu: hardware video transcoding: finds the Intel (Iris Xe/UHD/Arc), AMD or NVIDIA GPU, installs its drivers, checks it and records what it can do.
# shellcheck shell=bash
#
#   - detects the GPUs from sysfs (vendor, model, kernel driver, render node), prefers Intel, then AMD;
#   - NVIDIA (GPU_NVIDIA): installs the driver (Debian: nvidia-driver from contrib/non-free; Ubuntu:
#     ubuntu-drivers) and NVIDIA's container toolkit (Docker gets the nvidia runtime), and records what its
#     NVENC/NVDEC can do from the card's generation (nvidia-smi compute capability); a new driver needs one
#     reboot. Used when there is no Intel/AMD GPU (auto), always (yes), or when GPU_DEVICE names it;
#   - installs the VA-API driver (Intel: iHD, the non-free build when the distribution has it; AMD:
#     Mesa), the GPU firmware, vainfo and intel-gpu-tools;
#   - Intel Gen9-Gen11 (Skylake to Ice Lake): turns on GuC/HuC (i915 enable_guc=2) when the HuC is not
#     already running, for low-power encoding (one reboot); Gen12+ (Iris Xe, Arc) load it by default;
#   - adds the admin to the render and video groups;
#   - runs vainfo and writes what the GPU decodes and encodes to /etc/serverforge/gpu/gpu.json, which
#     medialink uses to switch on Intel QuickSync (or VA-API) in Jellyfin with exactly those codecs,
#     and the anvil screen shows.
#
# Paths can be moved for tests: GPU_SYSFS, GPU_DEBUGFS, GPU_ETC, GPU_MODPROBE_DIR, GPU_REBOOT_FLAG,
# GPU_I915_PARAM, GPU_APT_DIR.

# _gpu_nvenc CC : {decode, encode, lowpower} for an NVIDIA compute capability (NVIDIA's NVENC/NVDEC
# support matrix: Pascal 6.x, Turing 7.5, Ampere 8.0/8.6, Ada 8.9, Blackwell 10+/12+)
_gpu_nvenc() {
  awk -v cc="$1" 'BEGIN {
    if (cc >= 8.9)      { d = "h264 hevc hevc10 vp9 vp9_10 av1 mpeg2 vc1"; e = "h264 hevc av1" }
    else if (cc >= 8.6) { d = "h264 hevc hevc10 vp9 vp9_10 av1 mpeg2 vc1"; e = "h264 hevc" }
    else if (cc >= 7.5) { d = "h264 hevc hevc10 vp9 vp9_10 mpeg2 vc1"; e = "h264 hevc" }
    else if (cc >= 6.0) { d = "h264 hevc hevc10 vp9 mpeg2 vc1"; e = "h264 hevc" }
    else                { d = "h264 mpeg2 vc1"; e = "h264" }
    n = split(d, a, " "); s = ""; for (i = 1; i <= n; i++) s = s (i > 1 ? "," : "") "\"" a[i] "\""
    m = split(e, b, " "); t = ""; for (i = 1; i <= m; i++) t = t (i > 1 ? "," : "") "\"" b[i] "\""
    printf "{\"decode\":[%s],\"encode\":[%s],\"lowpower\":[]}\n", s, t
  }'
}

# _gpu_nvidia MODEL : the driver, the container toolkit, and gpu.json when the driver runs
_gpu_nvidia() {
  local model="$1" etc="${GPU_ETC:-/etc/serverforge/gpu}" apt="${GPU_APT_DIR:-/etc/apt}" reboot=0
  log "GPU: $model (NVIDIA): driver and container toolkit"
  if is_debian_family; then
    if [[ "$OS_ID" == ubuntu ]] && { have ubuntu-drivers || pkg_install ubuntu-drivers-common; }; then
      # the recommended driver for this card (it brings the NVENC/NVDEC libraries)
      if ! have nvidia-smi; then run ubuntu-drivers install || { warn "ubuntu-drivers could not install the NVIDIA driver"; return 1; }; reboot=1; fi
    else
      if ! apt-cache policy nvidia-driver 2>/dev/null | grep -q 'Candidate: [0-9]'; then
        warn "the nvidia-driver package is not available: add contrib non-free non-free-firmware to your apt sources (then apt update) and run again"
        return 1
      fi
      pkg_installed nvidia-driver || reboot=1
      pkg_install "linux-headers-$(uname -r)" || warn "kernel headers for $(uname -r) are not available: the driver's kernel module may not build"
      pkg_install nvidia-driver firmware-misc-nonfree || { warn "could not install the NVIDIA driver"; return 1; }
    fi
    if have docker; then
      # NVIDIA's container toolkit, from NVIDIA's signed repository: Docker gets the nvidia runtime
      run install -m 0755 -d "$apt/keyrings"
      if [[ ! -s "$apt/keyrings/nvidia-container-toolkit.gpg" ]]; then
        if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would fetch NVIDIA's container toolkit key into $apt/keyrings"
        else curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | gpg --dearmor -o "$apt/keyrings/nvidia-container-toolkit.gpg" \
               || { warn "could not fetch NVIDIA's repository key"; return 1; }
        fi
      fi
      write_file "$apt/sources.list.d/nvidia-container-toolkit.list" 0644 <<EOF
# managed by serverforge (gpu): NVIDIA Container Toolkit
deb [signed-by=$apt/keyrings/nvidia-container-toolkit.gpg] https://nvidia.github.io/libnvidia-container/stable/deb/\$(ARCH) /
EOF
      [[ "$FILE_CHANGED" -eq 1 ]] && _APT_UPDATED=1   # the next install refreshes the package lists first
      pkg_install nvidia-container-toolkit || { warn "could not install nvidia-container-toolkit"; return 1; }
      local before=""
      [[ -f /etc/docker/daemon.json ]] && before="$(sha256sum /etc/docker/daemon.json)"
      run nvidia-ctk runtime configure --runtime=docker >/dev/null || warn "nvidia-ctk could not add the nvidia runtime to Docker"
      if [[ "$DRY_RUN" != 1 && "$before" != "$( [[ -f /etc/docker/daemon.json ]] && sha256sum /etc/docker/daemon.json)" ]]; then run systemctl restart docker; fi
    else
      log "no Docker yet: the container toolkit comes with the next run after docker is set up"
    fi
  else
    warn "NVIDIA on $OS_ID: install the driver and nvidia-container-toolkit by hand (serverforge sets them up on Debian and Ubuntu)"
  fi

  # ---- what it can do, once the driver runs
  if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would read the card with nvidia-smi and record NVENC/NVDEC in $etc/gpu.json"; return 0; fi
  local info name drv cc
  if ! info="$(nvidia-smi --query-gpu=name,driver_version,compute_cap --format=csv,noheader 2>/dev/null | head -n1)" || [[ -z "$info" ]]; then
    touch "${GPU_REBOOT_FLAG:-/var/run/reboot-required}" 2>/dev/null || true
    log "the NVIDIA driver is installed but not running yet: reboot, then run serverforge again to record what the card can do"
    [[ -f "$etc/gpu.json" ]] && run rm -f "$etc/gpu.json"
    run install -d -m 0755 "$etc"
    printf '%s\n' "$model" | write_file "$etc/nvidia-pending" 0644
    return 0
  fi
  [[ -f "$etc/nvidia-pending" ]] && run rm -f "$etc/nvidia-pending"
  IFS=',' read -r name drv cc <<<"$info"
  name="$(trim "$name")" drv="$(trim "$drv")" cc="$(trim "$cc")"
  [[ "$cc" =~ ^[0-9]+\.[0-9]+$ ]] || cc="0.0"
  run install -d -m 0755 "$etc"
  write_file "$etc/gpu.json" 0644 < <(jq -n --argjson caps "$(_gpu_nvenc "$cc")" --arg model "${name:-$model}" --arg drv "$drv" --arg cc "$cc" --argjson reboot "$reboot" \
    '{vendor: "nvidia", model: $model, kernel_driver: "nvidia", device: "/dev/nvidia0", driver_version: $drv, compute_capability: $cc,
      method: "nvenc", huc: "n/a", reboot_pending: ($reboot == 1)} + $caps')
  ok "GPU ready: ${name:-$model}, driver $drv ($(jq -r '"decodes " + (.decode | join(" ")) + "; encodes " + (.encode | join(" "))' "$etc/gpu.json"))"
  return 0
}

# _gpu_list : one line per render node: "renderD128 vendor device driver pci-slot"
_gpu_list() {
  local sys="${GPU_SYSFS:-/sys/class/drm}" n dev
  for n in "$sys"/renderD*; do
    [[ -e "$n/device/vendor" ]] || continue
    dev="$n/device"
    printf '%s %s %s %s %s\n' "${n##*/}" "$(cat "$dev/vendor")" "$(cat "$dev/device" 2>/dev/null || echo 0x0000)" \
      "$(basename "$(readlink "$dev/driver" 2>/dev/null || echo none)")" "$(basename "$(readlink "$dev" 2>/dev/null || echo unknown)")"
  done
  return 0
}

# _gpu_model SLOT : "Intel Corporation Arrow Lake-S [Intel Graphics]" (from lspci when it is there)
_gpu_model() {
  local m=""
  if have lspci; then m="$(lspci -s "$1" 2>/dev/null | head -n1 | sed -E 's/^[^ ]+ [^:]+: //; s/ \(rev [0-9a-f]+\)$//')"; fi
  printf '%s' "$m"
}

# _gpu_caps < vainfo-output : JSON {decode, encode, lowpower} with codec names
_gpu_caps() {
  awk '
    function add(set, c) { if (!((set, c) in seen)) { seen[set, c] = 1; list[set] = list[set] (list[set] ? "," : "") "\"" c "\"" } }
    /VAProfile[A-Za-z0-9_]+[ \t]*:[ \t]*VAEntrypoint/ {
      p = $1; sub(/:$/, "", p); e = $NF
      c = ""
      if (p ~ /^VAProfileH264/) c = "h264"
      else if (p == "VAProfileHEVCMain") c = "hevc"
      else if (p == "VAProfileHEVCMain10") c = "hevc10"
      else if (p == "VAProfileVP9Profile0") c = "vp9"
      else if (p == "VAProfileVP9Profile2") c = "vp9_10"
      else if (p ~ /^VAProfileAV1Profile0/) c = "av1"
      else if (p ~ /^VAProfileMPEG2/) c = "mpeg2"
      else if (p ~ /^VAProfileVC1/) c = "vc1"
      else if (p ~ /^VAProfileVP8/) c = "vp8"
      if (c == "") next
      if (e == "VAEntrypointVLD") add("decode", c)
      else if (e == "VAEntrypointEncSliceLP") { add("encode", c); add("lowpower", c) }
      else if (e == "VAEntrypointEncSlice") add("encode", c)
    }
    END { printf "{\"decode\":[%s],\"encode\":[%s],\"lowpower\":[%s]}", list["decode"], list["encode"], list["lowpower"] }'
}

# _gpu_huc NODE : running | off | none (no microcontrollers on this GPU) | unknown
_gpu_huc() {
  local dbg="${GPU_DEBUGFS:-/sys/kernel/debug/dri}" minor f
  minor="${1#renderD}"; minor=$((minor - 128))
  for f in "$dbg/$minor"/gt*/uc/huc_info "$dbg/$minor"/gt/uc/huc_info; do
    [[ -r "$f" ]] || continue
    if grep -qiE 'status: *(running|authenticated|loaded)|authenticated: *yes' "$f"; then echo running; else echo off; fi
    return 0
  done
  if [[ -d "$dbg/$minor" ]]; then
    ls -d "$dbg/$minor"/gt*/uc >/dev/null 2>&1 && echo off || echo none
  else
    echo unknown
  fi
}

module_gpu() {
  cfg GPU_DEVICE ""          # e.g. renderD129 when there are several GPUs; default: the first Intel, else AMD
  cfg GPU_INTEL_GUC "auto"   # auto | yes | no : i915 enable_guc=2 (HuC low-power encoding) on Gen9-Gen11
  cfg GPU_NVIDIA "auto"      # auto (when there is no Intel/AMD GPU) | yes (set it up and use it) | no
  local etc="${GPU_ETC:-/etc/serverforge/gpu}" mp="${GPU_MODPROBE_DIR:-/etc/modprobe.d}"
  [[ "$GPU_INTEL_GUC" =~ ^(auto|yes|no)$ ]] || die "GPU_INTEL_GUC must be auto, yes or no (got '$GPU_INTEL_GUC')"
  [[ "$GPU_NVIDIA" =~ ^(auto|yes|no)$ ]] || die "GPU_NVIDIA must be auto, yes or no (got '$GPU_NVIDIA')"

  local node vendor device driver slot pick="" nvidia="" nvnode="" line
  local -a all=()
  mapfile -t all < <(_gpu_list)
  for line in "${all[@]}"; do
    read -r node vendor device driver slot <<<"$line"
    case "$vendor" in
      0x10de) nvidia="$(_gpu_model "$slot")"; nvidia="${nvidia:-NVIDIA $device}"; nvnode="$node" ;;
    esac
    if [[ -n "$GPU_DEVICE" ]]; then
      [[ "$node" == "${GPU_DEVICE##*/}" && ( "$vendor" == 0x8086 || "$vendor" == 0x1002 ) ]] && pick="$line"
      continue
    fi
    if [[ "$vendor" == 0x8086 ]] && [[ -z "$pick" || "${pick#* }" != 0x8086* ]]; then pick="$line"
    elif [[ "$vendor" == 0x1002 && -z "$pick" ]]; then pick="$line"; fi
  done
  # NVIDIA: when GPU_DEVICE names it, when asked (yes), or when it is the only one that can transcode (auto)
  if [[ -n "$nvidia" && "$GPU_NVIDIA" != no ]] && { [[ -n "$GPU_DEVICE" && "${GPU_DEVICE##*/}" == "$nvnode" ]] || [[ "$GPU_NVIDIA" == yes ]] || [[ -z "$pick" && -z "$GPU_DEVICE" ]]; }; then
    _gpu_nvidia "$nvidia"
    return $?
  fi
  [[ -n "$nvidia" ]] && log "NVIDIA GPU found ($nvidia): not used (GPU_NVIDIA=$GPU_NVIDIA$([[ -n "$pick" ]] && echo ", the $(case "${pick#* }" in 0x8086*) echo Intel ;; *) echo AMD ;; esac) GPU transcodes"))"
  if [[ -z "$pick" ]]; then
    [[ -n "$GPU_DEVICE" ]] && die "GPU_DEVICE '$GPU_DEVICE' is not a render node of a GPU on this machine"
    log "no Intel or AMD GPU: video is transcoded on the CPU"
    [[ -f "$etc/gpu.json" ]] && run rm -f "$etc/gpu.json"
    return 0
  fi
  read -r node vendor device driver slot <<<"$pick"
  local brand method model
  if [[ "$vendor" == 0x8086 ]]; then brand=intel method=qsv; else brand=amd method=vaapi; fi
  model="$(_gpu_model "$slot")"; model="${model:-$brand GPU $device}"
  log "GPU: $model (driver $driver, /dev/dri/$node)"

  # ---- drivers, firmware, tools ----
  pkg_install pciutils || true
  if is_debian_family; then
    local pkgs=(vainfo)
    if [[ $brand == intel ]]; then
      pkgs+=(intel-gpu-tools)
      # the non-free iHD build adds the encoders for some codecs; it needs non-free / multiverse
      if apt-cache policy intel-media-va-driver-non-free 2>/dev/null | grep -q 'Candidate: [0-9]'; then
        pkgs+=(intel-media-va-driver-non-free)
      else
        pkgs+=(intel-media-va-driver)
      fi
      if [[ "$OS_ID" == debian ]]; then pkgs+=(firmware-misc-nonfree); else pkgs+=(linux-firmware); fi
    else
      pkgs+=(mesa-va-drivers)
      if [[ "$OS_ID" == debian ]]; then pkgs+=(firmware-amd-graphics); else pkgs+=(linux-firmware); fi
    fi
    local p
    for p in "${pkgs[@]}"; do pkg_install "$p" || warn "package unavailable: $p (enable non-free / non-free-firmware or multiverse to get it)"; done
  elif is_rhel_family; then
    if [[ $brand == intel ]]; then pkg_install libva-utils intel-media-driver igt-gpu-tools || warn "Intel media driver not available (it is in RPM Fusion / EPEL)"
    else pkg_install libva-utils mesa-va-drivers || warn "Mesa VA-API drivers not available"; fi
  fi

  # ---- Intel GuC / HuC ----
  local huc="n/a" reboot=0
  if [[ $brand == intel && "$driver" == i915 ]]; then
    huc="$(_gpu_huc "$node")"
    local want=0
    case "$GPU_INTEL_GUC" in yes) want=1 ;; auto) [[ "$huc" == off ]] && want=1 ;; esac
    if [[ $want -eq 1 ]]; then
      write_file "$mp/serverforge-i915.conf" 0644 <<'EOF'
# managed by serverforge (gpu): load the GuC/HuC firmware, for low-power hardware encoding (Gen9-Gen11)
options i915 enable_guc=2
EOF
      if [[ "$FILE_CHANGED" -eq 1 ]]; then
        reboot=1
        if have update-initramfs; then run update-initramfs -u || warn "update-initramfs failed"
        elif have dracut; then run dracut -f || warn "dracut failed"; fi
        [[ "$DRY_RUN" == 1 ]] || touch "${GPU_REBOOT_FLAG:-/var/run/reboot-required}" 2>/dev/null || true
        log "GuC/HuC turned on for the next boot (i915 enable_guc=2): reboot to use low-power encoding"
      fi
    elif [[ "$GPU_INTEL_GUC" == no ]]; then
      [[ -f "$mp/serverforge-i915.conf" ]] && grep -q "managed by serverforge" "$mp/serverforge-i915.conf" && run rm -f "$mp/serverforge-i915.conf"
    fi
    # pending until the running kernel has the setting we asked for
    local active want_guc=""
    active="$(cat "${GPU_I915_PARAM:-/sys/module/i915/parameters/enable_guc}" 2>/dev/null || true)"
    grep -qs '^options i915 enable_guc=2' "$mp/serverforge-i915.conf" && want_guc=2
    if [[ -n "$want_guc" && "$active" != "$want_guc" ]]; then reboot=1; fi
  fi

  # ---- groups ----
  local g
  for g in render video; do
    if getent group "$g" >/dev/null && id "$ADMIN_USER" >/dev/null 2>&1 && ! id -nG "$ADMIN_USER" | tr ' ' '\n' | grep -qx "$g"; then
      run usermod -aG "$g" "$ADMIN_USER"
    fi
  done

  # ---- check it and record what it can do ----
  if [[ "$DRY_RUN" == 1 ]]; then
    log "[dry-run] would check /dev/dri/$node with vainfo and record its codecs in $etc/gpu.json"
    return 0
  fi
  local out caps va
  out="$(vainfo --display drm --device "/dev/dri/$node" 2>&1)" || {
    warn "vainfo could not use /dev/dri/$node: hardware transcoding will not work until this is fixed. It said:"
    printf '%s\n' "$out" | tail -n 5 | sed 's/^/    /' >&2
    return 1
  }
  caps="$(_gpu_caps <<<"$out")"
  va="$(sed -n 's/^vainfo: Driver version: //p' <<<"$out" | head -n1)"
  run install -d -m 0755 "$etc"
  write_file "$etc/gpu.json" 0644 < <(jq -n --argjson caps "$caps" \
    --arg brand "$brand" --arg method "$method" --arg model "$model" --arg driver "$driver" \
    --arg node "/dev/dri/$node" --arg va "$va" --arg huc "$huc" --arg nvidia "$nvidia" --argjson reboot "$reboot" \
    '{vendor: $brand, model: $model, kernel_driver: $driver, device: $node, va_driver: $va,
      method: $method, huc: $huc, reboot_pending: ($reboot == 1)} + $caps
      + (if $nvidia != "" then {other_gpus: [$nvidia]} else {} end)')
  ok "GPU ready: $model ($(jq -r '"decodes " + (.decode | join(" ")) + "; encodes " + (.encode | join(" "))' "$etc/gpu.json"))"
  return 0
}
