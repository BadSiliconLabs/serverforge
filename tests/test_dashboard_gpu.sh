#!/usr/bin/env bash
# dashboard/gpuload.py, against fakes in a temp dir: intel_gpu_top's JSON as it streams (cut anywhere), the
# engines folded into classes, AMD's sysfs, nvidia-smi, the snapshot service writing its file (and saying why
# when the tool is missing or stops), the dashboard ignoring an old snapshot; and the module's unit only with a GPU.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
PY="${SF_TEST_PY:-python3}"

echo "== the parts"
cat >"$T/t.py" <<'EOF'
import json, os, sys, time
sys.path.insert(0, sys.argv[1] + "/dashboard"); T = sys.argv[2]
from gpuload import JsonStream, intel_sample, amd_sample, nvidia_sample, gpu_load_read
objs = [{"period": {"duration": 1000}, "frequency": {"requested": 1300, "actual": 1250.4, "unit": "MHz"}, "power": {"GPU": 4.56, "Package": 12},
         "engines": {"Render/3D/0": {"busy": 12.5}, "Blitter/0": {"busy": 0}, "Video/0": {"busy": 40.0}, "Video/1": {"busy": 61.25},
                     "VideoEnhance/0": {"busy": 30.0}}, "clients": {"4711": {"name": "ffmpeg \"x\" {y}", "pid": "4711"}}},
        {"engines": {"Render/3D": {"busy": 1}, "Video": {"busy": 2}, "VideoEnhance": {"busy": 3}}}]
text = "[\n" + ",\n".join(json.dumps(o, indent="\t") for o in objs)  # no closing ] while it streams
js, got = JsonStream(), []
for i in range(0, len(text), 7):
    got += js.feed(text[i:i + 7])
print("stream", len(got) == 2 and got[0]["clients"]["4711"]["name"] == 'ffmpeg "x" {y}')
s = intel_sample(got[0])
print("intel", s["engines"] == {"render": 12.5, "copy": 0.0, "video": 61.2, "enhance": 30.0} or s["engines"], s["busy"] == 61.2 or s["busy"], s["freq_mhz"] == 1250, s["power_w"] == 4.6)
print("intel-old", intel_sample(got[1])["engines"] == {"render": 1.0, "video": 2.0, "enhance": 3.0})
d = T + "/sys/class/drm/renderD128/device"; os.makedirs(d + "/hwmon/hwmon3")
open(d + "/gpu_busy_percent", "w").write("37\n"); open(d + "/vcn_busy_percent", "w").write("55\n"); open(d + "/hwmon/hwmon3/temp1_input", "w").write("61000\n")
a = amd_sample("/dev/dri/renderD128", T + "/sys")
print("amd", a == {"vendor": "amd", "busy": 37.0, "engines": {"render": 37.0, "video": 55.0}, "temp_c": 61} or a)
print("amd-none", "error" in amd_sample(None, T + "/nosys"))
n = nvidia_sample(T + "/fake-smi")
print("nvidia", n["busy"] == 23 and n["encoder"] == 41 and n["decoder"] == 7 and n["temp_c"] == 58 and n["engines"]["video"] == 41 and "freq_mhz" not in n or n)
print("nvidia-fail", "error" in nvidia_sample(T + "/no-such-smi"))
open(T + "/old.json", "w").write(json.dumps({"time": time.time() - 300, "busy": 5}))
open(T + "/new.json", "w").write(json.dumps({"time": time.time(), "busy": 5}))
print("read", gpu_load_read(T + "/old.json") is None and gpu_load_read(T + "/new.json")["busy"] == 5 and gpu_load_read(T + "/none.json") is None)
EOF
printf '#!/bin/sh\necho "23, 41, 7, 58, 31.20, [N/A]"\n' >"$T/fake-smi"; chmod +x "$T/fake-smi"
out="$("$PY" -I "$T/t.py" "$HERE" "$T" 2>&1)"
chk() { grep -qx "$1" <<<"$out" && ok "$2" || bad "$2: $(grep "^${1%% *}" <<<"$out")"; }
chk "stream True" "intel_gpu_top's JSON array as it streams, cut anywhere (braces and quotes inside strings too)"
chk "intel True True True True" "Intel: engines by class (the busiest of each), busy = the busiest, MHz, watts"
chk "intel-old True" "Intel: older engine names (no /0)"
chk "amd True" "AMD: gpu_busy_percent, the video engine, the temperature"
chk "amd-none True" "AMD without the driver's file: says so"
chk "nvidia True" "NVIDIA: GPU, encoder and decoder load, temperature; [N/A] left out"
chk "nvidia-fail True" "nvidia-smi missing: says so"
chk "read True" "an old or missing snapshot: nothing shown"

echo "== the service"
cat >"$T/fake-igt" <<EOS
#!/bin/sh
echo "\$*" >"$T/igt.args"
printf '[\n{\n\t"engines": {"Render/3D/0": {"busy": 5.0}, "Video/0": {"busy": 77.7}}\n}'
sleep 1
exit 1
EOS
chmod +x "$T/fake-igt"
echo '{"vendor":"intel","device":"/dev/dri/renderD128","model":"Intel UHD 770"}' >"$T/gpu.json"
"$PY" -I "$HERE/dashboard/app.py" --gpu-snapshot --gpu-json "$T/gpu.json" --out "$T/load.json" --interval 2 --gpu-tool "$T/fake-igt" &
for _ in $(seq 20); do [[ -s "$T/load.json" ]] && break; sleep 0.2; done
[[ "$(jq -r '.busy, .engines.video' "$T/load.json" 2>/dev/null | paste -sd,)" == "77.7,77.7" && "$(cat "$T/igt.args")" == "-J -s 2000 -d drm:/dev/dri/renderD128" ]] \
  && ok "Intel: intel_gpu_top -J on the recorded device, every interval; the file written as samples come" || bad "intel service: $(cat "$T/load.json" "$T/igt.args" 2>&1)"
sleep 1.5
jq -e '.error | test("stopped")' "$T/load.json" >/dev/null && ok "intel_gpu_top stops: the file says so (and it starts it again later)" || bad "no error: $(cat "$T/load.json")"
kill %1 2>/dev/null; wait 2>/dev/null || true
echo '{"vendor":"intel"}' >"$T/gpu.json"; rm -f "$T/load.json"
"$PY" -I "$HERE/dashboard/app.py" --gpu-snapshot --gpu-json "$T/gpu.json" --out "$T/load.json" --gpu-tool "" &
for _ in $(seq 20); do [[ -s "$T/load.json" ]] && break; sleep 0.2; done
kill %1 2>/dev/null; wait 2>/dev/null || true
if command -v intel_gpu_top >/dev/null; then ok "(intel_gpu_top installed here: the missing-tool case not checked)"
else jq -e '.error | test("intel-gpu-tools")' "$T/load.json" >/dev/null && ok "intel_gpu_top not installed: says which package" || bad "missing tool: $(cat "$T/load.json" 2>&1)"; fi

echo "== the module"
grep -q 'gpu_snapshot:$gsnap' "$HERE/modules/dashboard.sh" && grep -q 'if \[\[ -f "$gj" \]\]' "$HERE/modules/dashboard.sh" \
  && ok "the GPU service only when the gpu module recorded a GPU; its file in the dashboard's config" || bad "module wiring"

[[ $fail -eq 0 ]] && echo "DASHBOARD GPU TESTS PASSED" || { echo "DASHBOARD GPU TESTS FAILED"; exit 1; }
