#!/usr/bin/env bash
# modules/gpu.sh against a fake sysfs/debugfs, stub tools, and recorded vainfo output (the Arc one is
# from a real Intel Arrow Lake iGPU): detection, GuC/HuC, what gets recorded, failures, dry run.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
FX="$HERE/tests/fixtures"
mkdir -p "$T/bin"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$T/bin/$1"; chmod +x "$T/bin/$1"; }
stub dpkg 'exit 0'                                                     # every package "installed"
stub apt-cache 'echo "  Candidate: 25.2.3+ds1-1"'
stub usermod "echo \"usermod \$*\" >>'$T/calls.log'"
stub update-initramfs "echo \"update-initramfs \$*\" >>'$T/calls.log'"
stub lspci 'case "$2" in
  0000:00:02.0) echo "00:02.0 VGA compatible controller: Intel Corporation Arrow Lake-S [Intel Graphics] (rev 06)" ;;
  0000:00:03.0) echo "00:03.0 VGA compatible controller: Intel Corporation Device 9a49 (rev 01)" ;;
  0000:02:00.0) echo "02:00.0 VGA compatible controller: NVIDIA Corporation GB203M [GeForce RTX 5080 Max-Q / Mobile] (rev a1)" ;;
  0000:05:00.0) echo "05:00.0 VGA compatible controller: Advanced Micro Devices, Inc. [AMD/ATI] Renoir (rev c1)" ;;
esac'
stub vainfo "[[ -n \"\${VAINFO_FAIL:-}\" ]] && { echo 'vaInitialize failed with error code -1 (unknown libva error)'; exit 1; }
echo \"vainfo \$*\" >>'$T/calls.log'; cat \"\$VAINFO_FIXTURE\""

# fake_gpu NODE VENDOR DEVICE DRIVER SLOT : a render node in the fake sysfs
fake_gpu() {
  local s="$T/sys" d="$T/devices/$5"
  mkdir -p "$s" "$d" "$T/drivers/$4"
  printf '%s\n' "$2" >"$d/vendor"; printf '%s\n' "$3" >"$d/device"
  ln -sfn "$T/drivers/$4" "$d/driver"
  mkdir -p "$s/$1"; ln -sfn "$d" "$s/$1/device"
}
# huc NODE STATUS : what i915's debugfs says about the HuC (none = no microcontrollers at all)
huc() {
  local m=$(( ${1#renderD} - 128 )) d="$T/debug/$(( ${1#renderD} - 128 ))"
  mkdir -p "$d"
  case "$2" in
    none) ;;
    *) mkdir -p "$d/gt/uc"; printf 'HuC firmware: i915/kbl_huc_4.0.0.bin\n\tstatus: %s\n' "$2" >"$d/gt/uc/huc_info" ;;
  esac
  : "$m"
}
run_gpu() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN="${DRY:-0}" ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=gpu
  export GPU_SYSFS="$T/sys" GPU_DEBUGFS="$T/debug" GPU_ETC="$T/etc/gpu" GPU_MODPROBE_DIR="$T/modprobe.d" GPU_REBOOT_FLAG="$T/reboot-required"
  export GPU_I915_PARAM="$T/i915-enable_guc"
  ADMIN_USER="$(id -un)"; export ADMIN_USER
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  # an OS_ID the test asks for wins over this machine's (CI runs on Ubuntu, which takes another NVIDIA path)
  for kv in "$@"; do [[ "$kv" == OS_ID=* ]] && OS_ID="${kv#OS_ID=}"; done
  # shellcheck disable=SC1091
  . "$HERE/modules/gpu.sh"
  module_gpu
)
J="$T/etc/gpu/gpu.json"
jqok() { if jq -e "$2" "$J" >/dev/null 2>&1; then ok "$1"; else bad "$1: $(jq -c . "$J" 2>/dev/null || echo 'no gpu.json')"; fi; }

echo "== Intel Arc iGPU (real vainfo output) next to an NVIDIA card"
fake_gpu renderD128 0x8086 0x7d67 i915 0000:00:02.0
fake_gpu renderD129 0x10de 0x2c59 nvidia 0000:02:00.0
huc renderD128 running
set +e; run_gpu VAINFO_FIXTURE="$FX/vainfo-intel-arc.txt" >"$T/run1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "Arc run failed"; tail "$T/run1.log"; }
jqok "Intel picked, QuickSync, its render node" '.vendor == "intel" and .method == "qsv" and .device == "/dev/dri/renderD128" and .kernel_driver == "i915"'
jqok "model from lspci" '.model == "Intel Corporation Arrow Lake-S [Intel Graphics]"'
jqok "decodes AV1, HEVC 10-bit, VP9 10-bit" '(.decode | index("av1")) and (.decode | index("hevc10")) and (.decode | index("vp9_10"))'
jqok "encodes H.264, HEVC 10-bit and AV1" '(.encode | index("h264")) and (.encode | index("hevc10")) and (.encode | index("av1"))'
jqok "the NVIDIA card is listed as another GPU" '.other_gpus == ["NVIDIA Corporation GB203M [GeForce RTX 5080 Max-Q / Mobile]"]'
jqok "HuC running: nothing to change" '.huc == "running" and (.reboot_pending | not)'
[[ ! -e "$T/modprobe.d/serverforge-i915.conf" ]] && ok "no GuC option when the HuC already runs" || bad "GuC option written needlessly"
grep -q "usermod -aG render" "$T/calls.log" || grep -qw render <<<"$(id -nG)" && ok "admin added to the render group" || bad "render group"
grep -q "NVIDIA GPU found.*not used (GPU_NVIDIA=auto, the Intel GPU transcodes)" "$T/run1.log" && ok "says the NVIDIA card is not used, and why" || bad "no NVIDIA note: $(grep NVIDIA "$T/run1.log")"
[[ "$(stat -c %a "$J")" == 644 ]] && ok "gpu.json readable by everyone (no secrets; the anvil screen reads it)" || bad "gpu.json mode"

echo "== Intel Gen9-11 with the HuC off: GuC/HuC on, one reboot"
rm -rf "${T:?}/sys" "${T:?}/devices" "${T:?}/debug"; : >"$T/calls.log"
fake_gpu renderD128 0x8086 0x9a49 i915 0000:00:03.0
huc renderD128 "firmware not loaded"
set +e; run_gpu VAINFO_FIXTURE="$FX/vainfo-intel-irisxe.txt" >"$T/run2.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "HuC-off run failed"; tail "$T/run2.log"; }
grep -qx 'options i915 enable_guc=2' "$T/modprobe.d/serverforge-i915.conf" 2>/dev/null && ok "i915 enable_guc=2 written" || bad "no GuC option"
grep -q "update-initramfs -u" "$T/calls.log" && [[ -e "$T/reboot-required" ]] && ok "initramfs rebuilt, reboot flagged" || bad "initramfs/reboot"
jqok "recorded: HuC off, reboot pending, low-power encoders" '.huc == "off" and .reboot_pending and (.lowpower | index("hevc"))'
: >"$T/calls.log"
run_gpu VAINFO_FIXTURE="$FX/vainfo-intel-irisxe.txt" >/dev/null 2>&1
! grep -q update-initramfs "$T/calls.log" && ok "second run: nothing rebuilt" || bad "initramfs rebuilt again"
jqok "still pending until the kernel runs with it" '.reboot_pending'
echo 2 >"$T/i915-enable_guc"
run_gpu VAINFO_FIXTURE="$FX/vainfo-intel-irisxe.txt" >/dev/null 2>&1
jqok "after the reboot: no longer pending" '.reboot_pending | not'
rm -f "$T/i915-enable_guc"
run_gpu VAINFO_FIXTURE="$FX/vainfo-intel-irisxe.txt" GPU_INTEL_GUC=no >/dev/null 2>&1
[[ ! -e "$T/modprobe.d/serverforge-i915.conf" ]] && ok "GPU_INTEL_GUC=no takes it out again" || bad "GuC option kept"

echo "== AMD"
rm -rf "${T:?}/sys" "${T:?}/devices" "${T:?}/debug"
fake_gpu renderD128 0x1002 0x1636 amdgpu 0000:05:00.0
set +e; run_gpu VAINFO_FIXTURE="$FX/vainfo-amd.txt" >"$T/run3.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "AMD run failed"; tail "$T/run3.log"; }
jqok "AMD: VA-API, HEVC 10-bit encode, no VP9 encode" '.vendor == "amd" and .method == "vaapi" and .huc == "n/a" and (.encode | index("hevc10")) and ((.encode | index("vp9")) | not)'

echo "== failures and choices"
set +e; run_gpu VAINFO_FIXTURE="$FX/vainfo-amd.txt" VAINFO_FAIL=1 >"$T/run4.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "vainfo could not use /dev/dri/renderD128" "$T/run4.log" && grep -q "vaInitialize failed" "$T/run4.log" && ok "a GPU vainfo cannot use fails the module, with vainfo's words" || bad "vainfo failure (rc=$rc)"
fake_gpu renderD129 0x10de 0x2c59 nvidia 0000:02:00.0
set +e; run_gpu VAINFO_FIXTURE="$FX/vainfo-amd.txt" GPU_DEVICE=renderD140 >"$T/run5.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "GPU_DEVICE 'renderD140' is not a render node of a GPU" "$T/run5.log" && ok "GPU_DEVICE that is no GPU here is refused" || bad "GPU_DEVICE check: $(tail -2 "$T/run5.log")"
rm -rf "${T:?}/sys" "${T:?}/devices"
set +e; run_gpu VAINFO_FIXTURE="$FX/vainfo-amd.txt" >"$T/run6.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "no-GPU run failed"
[[ ! -e "$J" ]] && grep -q "no Intel or AMD GPU" "$T/run6.log" && ok "no GPU: says so, gpu.json removed" || bad "no-GPU case"

echo "== NVIDIA"
stub docker 'exit 0'
stub nvidia-ctk "echo \"nvidia-ctk \$*\" >>'$T/calls.log'"
stub systemctl "echo \"systemctl \$*\" >>'$T/calls.log'"
stub curl 'echo KEY'
stub gpg 'out=""; while [[ $# -gt 0 ]]; do [[ "$1" == -o ]] && out="$2"; shift; done; cat >"$out"'
stub nvidia-smi '[[ -n "${NVSMI_FAIL:-}" ]] && { echo "NVIDIA-SMI has failed because it could not communicate with the NVIDIA driver"; exit 9; }
echo "NVIDIA GeForce RTX 5080 Laptop GPU, 580.95.05, ${NV_CC:-12.0}"'
nvrun() { run_gpu VAINFO_FIXTURE="$FX/vainfo-amd.txt" GPU_APT_DIR="$T/apt" OS_ID=debian "$@"; }
rm -rf "${T:?}/sys" "${T:?}/devices" "${T:?}/etc"; : >"$T/calls.log"
fake_gpu renderD128 0x10de 0x2c59 nvidia 0000:02:00.0
nvrun >"$T/nv1.log" 2>&1 || { bad "nvidia run failed"; tail -5 "$T/nv1.log"; }
jqok "NVIDIA alone (auto): set up, NVENC, AV1 encoding on Blackwell" '.vendor == "nvidia" and .method == "nvenc" and .driver_version == "580.95.05" and (.encode | index("av1")) and (.decode | index("hevc10")) and .device == "/dev/nvidia0"'
grep -q "nvidia.github.io/libnvidia-container/stable/deb/\$(ARCH)" "$T/apt/sources.list.d/nvidia-container-toolkit.list" && grep -q "signed-by=$T/apt/keyrings/nvidia-container-toolkit.gpg" "$T/apt/sources.list.d/nvidia-container-toolkit.list" \
  && grep -q "nvidia-ctk runtime configure --runtime=docker" "$T/calls.log" && ok "the container toolkit from NVIDIA's signed repository; Docker gets the nvidia runtime" || bad "toolkit: $(cat "$T/calls.log")"
for c in "6.1:hevc10:av1" "7.5:vp9_10:av1" "8.6:av1:-" ; do
  IFS=: read -r cc dec noenc <<<"$c"
  NV_CC="$cc" nvrun >/dev/null 2>&1
  jq -e --arg d "$dec" --arg n "$noenc" '(.decode | index($d)) and (if $n == "-" then ((.encode | index("av1")) | not) else ((.encode | index($n)) | not) end)' "$J" >/dev/null || bad "codecs for compute capability $cc: $(jq -c '[.decode, .encode]' "$J")"
done; ok "codecs by generation (Pascal, Turing, Ampere: no AV1 encoding before Ada)"
NVSMI_FAIL=1 nvrun >"$T/nv2.log" 2>&1 || bad "pending driver run failed"
[[ ! -e "$J" && -s "$T/etc/gpu/nvidia-pending" && -e "$T/reboot-required" ]] && grep -q "reboot, then run serverforge again" "$T/nv2.log" \
  && ok "driver installed but not running yet: a reboot asked for, nothing recorded" || bad "pending driver: $(tail -2 "$T/nv2.log")"
fake_gpu renderD129 0x8086 0x9a49 i915 0000:00:03.0
huc renderD129 "RUNNING"
VAINFO_FIXTURE="$FX/vainfo-intel-irisxe.txt" GPU_APT_DIR="$T/apt" run_gpu >/dev/null 2>&1; jqok "Intel next to NVIDIA (auto): Intel transcodes" '.vendor == "intel"'
nvrun GPU_NVIDIA=yes >/dev/null 2>&1; jqok "GPU_NVIDIA=yes: the NVIDIA card instead" '.vendor == "nvidia"'
stub apt-cache 'echo "  Candidate: (none)"'
set +e; nvrun GPU_NVIDIA=yes >"$T/nv3.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "add contrib non-free non-free-firmware" "$T/nv3.log" && ok "Debian without non-free: says what to add" || bad "no non-free: rc=$rc"
stub apt-cache 'echo "  Candidate: 25.2.3+ds1-1"'
set +e; nvrun GPU_NVIDIA=maybe >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "GPU_NVIDIA: auto, yes or no" || bad "GPU_NVIDIA accepted junk"
rm -rf "${T:?}/sys" "${T:?}/devices" "${T:?}/etc"

echo "== dry run"
rm -rf "${T:?}/etc" "${T:?}/modprobe.d"; : >"$T/calls.log"
fake_gpu renderD128 0x8086 0x9a49 i915 0000:00:03.0
huc renderD128 "firmware not loaded"
DRY=1 run_gpu VAINFO_FIXTURE="$FX/vainfo-intel-irisxe.txt" >"$T/dry.log" 2>&1 || { bad "dry run failed"; tail "$T/dry.log"; }
[[ ! -e "$T/etc" && ! -e "$T/modprobe.d" ]] && ! grep -qE "^(vainfo|update-initramfs|usermod)" "$T/calls.log" && ok "dry run writes and runs nothing" || bad "dry run changed something: $(cat "$T/calls.log")"
grep -q "would write $T/modprobe.d/serverforge-i915.conf" "$T/dry.log" && ok "dry run lists the GuC change" || bad "dry run silent about GuC"

[[ $fail -eq 0 ]] && echo "GPU TESTS PASSED" || { echo "GPU TESTS FAILED"; exit 1; }
