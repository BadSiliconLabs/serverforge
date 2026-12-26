"""How busy the GPU is: a small root service (app.py --gpu-snapshot) writes it to a file the dashboard reads.

Intel: intel_gpu_top -J (it needs root: the i915/xe performance counters), read as it streams.
AMD: the amdgpu driver's gpu_busy_percent in sysfs. NVIDIA: nvidia-smi.
The file: {"time", "vendor", "busy" (%, the busiest engine), "engines": {"render", "video", "enhance", "copy"} (%),
"encoder", "decoder" (NVIDIA, %), "freq_mhz", "power_w", "temp_c", "error"}; any of them may be missing.
"""
import glob
import json
import os
import shutil
import subprocess
import sys
import time

ENGINE_CLASS = (("Render/3D", "render"), ("Video", "video"), ("VideoEnhance", "enhance"), ("Blitter", "copy"), ("Compute", "render"))


def intel_sample(obj):
    """one object of intel_gpu_top -J -> our fields"""
    engines = {}
    for name, e in (obj.get("engines") or {}).items():
        if not isinstance(e, dict):
            continue
        base = name.split("/")[0] if not name.startswith("Render/3D") else "Render/3D"
        # longest match first: VideoEnhance before Video
        for prefix, cls in sorted(ENGINE_CLASS, key=lambda x: -len(x[0])):
            if base == prefix or base.startswith(prefix):
                engines[cls] = max(engines.get(cls, 0.0), float(e.get("busy") or 0))
                break
    out = {"vendor": "intel", "engines": {k: round(v, 1) for k, v in engines.items()}}
    out["busy"] = round(max(engines.values()), 1) if engines else 0.0
    f = (obj.get("frequency") or {}).get("actual")
    if f is not None:
        out["freq_mhz"] = round(float(f))
    p = (obj.get("power") or {}).get("GPU")
    if p is not None:
        out["power_w"] = round(float(p), 1)
    return out


class JsonStream:
    """the objects of a JSON array that arrives in pieces ('[', '{...}', ',', '{...}' ...)"""

    def __init__(self):
        self.buf, self.depth, self.instr, self.esc, self.start = "", 0, False, False, None

    def feed(self, text):
        out = []
        for ch in text:
            if self.start is not None:
                self.buf += ch
            if self.instr:
                if self.esc:
                    self.esc = False
                elif ch == "\\":
                    self.esc = True
                elif ch == '"':
                    self.instr = False
                continue
            if ch == '"' and self.start is not None:
                self.instr = True
            elif ch == "{":
                if self.depth == 0:
                    self.start, self.buf = True, "{"
                self.depth += 1
            elif ch == "}" and self.depth:
                self.depth -= 1
                if self.depth == 0:
                    try:
                        out.append(json.loads(self.buf))
                    except ValueError:
                        pass
                    self.start, self.buf = None, ""
        return out


def amd_sample(dev, sysfs="/sys"):
    """dev: /dev/dri/renderD128 (or None: the first amdgpu card)"""
    node = os.path.basename(dev or "")
    paths = [f"{sysfs}/class/drm/{node}/device"] if node else []
    paths += sorted(glob.glob(f"{sysfs}/class/drm/card[0-9]*/device"))
    for d in paths:
        try:
            with open(os.path.join(d, "gpu_busy_percent")) as f:
                busy = float(f.read().strip())
        except (OSError, ValueError):
            continue
        out = {"vendor": "amd", "busy": busy}
        try:
            with open(os.path.join(d, "vcn_busy_percent")) as f:  # newer kernels: the video engine
                out["engines"] = {"render": busy, "video": float(f.read().strip())}
        except (OSError, ValueError):
            pass
        for t in glob.glob(os.path.join(d, "hwmon/hwmon*/temp1_input")):
            try:
                with open(t) as f:
                    out["temp_c"] = round(int(f.read()) / 1000)
            except (OSError, ValueError):
                pass
            break
        return out
    return {"vendor": "amd", "error": "no gpu_busy_percent (amdgpu driver)"}


def nvidia_sample(smi="nvidia-smi"):
    try:
        r = subprocess.run([smi, "--query-gpu=utilization.gpu,utilization.encoder,utilization.decoder,temperature.gpu,power.draw,clocks.gr",
                            "--format=csv,noheader,nounits"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"vendor": "nvidia", "error": str(e)}
    if r.returncode != 0 or not r.stdout.strip():
        return {"vendor": "nvidia", "error": (r.stderr or r.stdout).strip()[-200:] or "nvidia-smi failed"}
    vals = [v.strip() for v in r.stdout.splitlines()[0].split(",")]

    def num(i):
        try:
            return float(vals[i])
        except (IndexError, ValueError):
            return None
    out = {"vendor": "nvidia", "busy": num(0) or 0.0}
    for i, k in ((1, "encoder"), (2, "decoder"), (3, "temp_c"), (4, "power_w"), (5, "freq_mhz")):
        if num(i) is not None:
            out[k] = num(i)
    out["engines"] = {"render": out["busy"], "video": max(out.get("encoder", 0), out.get("decoder", 0))}
    return out


def write(out, data):
    data = dict(data, time=time.time())
    tmp = out + ".tmp"
    try:
        with open(tmp, "w") as f:
            json.dump(data, f)
        os.replace(tmp, out)
    except OSError as e:
        print("cannot write %s: %s" % (out, e), file=sys.stderr, flush=True)


def gpu_snapshot_loop(gpu_json, out, interval, tool=None, sysfs="/sys"):
    """Runs as its own (root) service. gpu_json: what the gpu module recorded (vendor, device)."""
    while True:
        try:
            with open(gpu_json) as f:
                g = json.load(f)
        except (OSError, ValueError):
            g = {}
        vendor = g.get("vendor") or ""
        if vendor == "intel":
            igt = tool or shutil.which("intel_gpu_top")
            if not igt:
                write(out, {"vendor": "intel", "error": "intel_gpu_top is not installed (intel-gpu-tools)"})
                time.sleep(60)
                continue
            cmd = [igt, "-J", "-s", str(int(interval * 1000))]
            if g.get("device"):
                cmd += ["-d", "drm:" + g["device"]]
            p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            js = JsonStream()
            # raw reads, not lines: a sample ends with "}" and the newline only comes with the next one
            while True:
                chunk = os.read(p.stdout.fileno(), 65536)
                if not chunk:
                    break
                for obj in js.feed(chunk.decode("utf-8", "replace")):
                    write(out, intel_sample(obj))
            err = p.stderr.read().decode("utf-8", "replace").strip()
            p.wait()
            write(out, {"vendor": "intel", "error": err[-200:] or "intel_gpu_top stopped (exit %s)" % p.returncode})
            time.sleep(30)
        elif vendor == "amd":
            write(out, amd_sample(g.get("device"), sysfs))
            time.sleep(interval)
        elif vendor == "nvidia":
            write(out, nvidia_sample(tool or "nvidia-smi"))
            time.sleep(interval)
        else:
            write(out, {"error": "no GPU set up (gpu module)"})
            time.sleep(300)


def gpu_load_read(path, max_age=60):
    """the snapshot, or None when there is none or it is old"""
    try:
        with open(path) as f:
            d = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(d, dict) or time.time() - float(d.get("time") or 0) > max_age:
        return None
    return d
