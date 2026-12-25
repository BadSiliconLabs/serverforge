"""serverforge dashboard: readers of the system (/proc, /sys, disks, RAID, GPU, links, the catalog, health) (part of app.py, imported by it). Part of serverforge (AGPL-3.0-or-later)."""
# ruff: noqa: F403,F405
from common import *  # noqa: F401,F403


# ----------------------------------------------------------------------------- system readers

def read(path, default=""):
    try:
        with open(path, "r", errors="replace") as f:
            return f.read()
    except OSError:
        return default


def human_ip_list():
    try:
        out = subprocess.run(["ip", "-4", "-o", "addr", "show", "scope", "global"], capture_output=True, text=True, timeout=2).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    # the server's own addresses; Docker's bridges (docker0, br-*, veth*) are not where anyone reaches it
    return [m.group(2) for m in re.finditer(r"^\d+:\s+(\S+)\s+inet (\d+\.\d+\.\d+\.\d+)/", out, re.M)
            if not m.group(1).startswith(("docker", "br-", "veth"))]


def os_pretty():
    for line in read("/etc/os-release").splitlines():
        if line.startswith("PRETTY_NAME="):
            return line.split("=", 1)[1].strip().strip('"')
    return "Linux"


def cpu_model():
    for line in read("/proc/cpuinfo").splitlines():
        if line.lower().startswith("model name"):
            return line.split(":", 1)[1].strip()
    return ""


def parse_cpu_stat():
    out = {}
    for line in read("/proc/stat").splitlines():
        if line.startswith("cpu"):
            p = line.split()
            v = [int(x) for x in p[1:9]]
            total = sum(v)
            idle = v[3] + v[4]
            out[p[0]] = (total, total - idle)
    return out


def parse_meminfo():
    m = {}
    for line in read("/proc/meminfo").splitlines():
        k, _, rest = line.partition(":")
        try:
            m[k] = int(rest.split()[0]) * 1024
        except (ValueError, IndexError):
            pass
    total = m.get("MemTotal", 0)
    avail = m.get("MemAvailable", m.get("MemFree", 0))
    return {
        "total": total, "used": total - avail, "available": avail,
        "cached": m.get("Cached", 0) + m.get("SReclaimable", 0), "buffers": m.get("Buffers", 0),
        "swap_total": m.get("SwapTotal", 0), "swap_used": m.get("SwapTotal", 0) - m.get("SwapFree", 0),
    }


SKIP_IF = ("lo", "veth", "br-", "docker", "virbr", "tap", "tun", "wg", "tailscale", "cni", "flannel")


def parse_net_dev():
    out = {}
    for line in read("/proc/net/dev").splitlines()[2:]:
        name, _, rest = line.partition(":")
        name = name.strip()
        f = rest.split()
        if len(f) >= 9:
            out[name] = (int(f[0]), int(f[8]))
    return out


def parse_diskstats():
    out = {}
    for line in read("/proc/diskstats").splitlines():
        p = line.split()
        if len(p) < 10:
            continue
        name = p[2]
        if name.startswith(("loop", "ram", "zram")) or not os.path.isdir("/sys/block/" + name):
            continue
        out[name] = (int(p[5]) * 512, int(p[9]) * 512)
    return out


_user_cache = {}


def uid_name(uid):
    if uid not in _user_cache:
        try:
            _user_cache[uid] = pwd.getpwuid(uid).pw_name
        except KeyError:
            _user_cache[uid] = str(uid)
    return _user_cache[uid]


def scan_procs():
    out = {}
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            raw = read("/proc/%s/stat" % pid)
            if not raw:
                continue
            lp, rp = raw.index("("), raw.rindex(")")
            comm = raw[lp + 1:rp]
            f = raw[rp + 2:].split()
            ticks = int(f[11]) + int(f[12])
            rss = int(read("/proc/%s/statm" % pid, "0 0").split()[1]) * PAGE
            if rss == 0:  # kernel threads
                continue
            uid = os.stat("/proc/%s" % pid).st_uid
            out[int(pid)] = {"pid": int(pid), "name": comm, "state": f[0], "ticks": ticks, "rss": rss, "user": uid_name(uid)}
        except (OSError, ValueError, IndexError):
            continue
    return out


def cmdline(pid):
    c = read("/proc/%d/cmdline" % pid).replace("\0", " ").strip()
    return c[:120]


def read_temps():
    temps = []
    base = "/sys/class/hwmon"
    try:
        for h in sorted(os.listdir(base)):
            name = read("%s/%s/name" % (base, h)).strip()
            for fn in sorted(os.listdir("%s/%s" % (base, h))):
                if fn.startswith("temp") and fn.endswith("_input"):
                    v = read("%s/%s/%s" % (base, h, fn)).strip()
                    label = read("%s/%s/%s" % (base, h, fn.replace("_input", "_label"))).strip() or fn.split("_")[0]
                    if v.lstrip("-").isdigit():
                        temps.append({"label": "%s %s" % (name, label), "c": int(v) / 1000.0})
    except OSError:
        pass
    if not temps:
        try:
            for z in sorted(os.listdir("/sys/class/thermal")):
                if z.startswith("thermal_zone"):
                    v = read("/sys/class/thermal/%s/temp" % z).strip()
                    if v.lstrip("-").isdigit():
                        temps.append({"label": read("/sys/class/thermal/%s/type" % z).strip() or z, "c": int(v) / 1000.0})
        except OSError:
            pass
    return temps[:12]


REAL_FS = {"ext2", "ext3", "ext4", "xfs", "btrfs", "zfs", "f2fs", "vfat", "exfat", "ntfs", "ntfs3", "fuseblk", "nfs", "nfs4", "cifs", "reiserfs", "jfs"}


def disk_usage():
    seen, out = set(), []
    for line in read("/proc/mounts").splitlines():
        p = line.split()
        if len(p) < 3:
            continue
        dev, mnt, fs = p[0], p[1].replace("\\040", " "), p[2]
        if fs not in REAL_FS or dev in seen or mnt.startswith(("/var/lib/docker", "/var/lib/containers", "/snap")):
            continue
        seen.add(dev)
        try:
            st = os.statvfs(mnt)
        except OSError:
            continue
        total = st.f_blocks * st.f_frsize
        if total == 0:
            continue
        free = st.f_bavail * st.f_frsize
        inodes = st.f_files
        out.append({
            "device": dev, "mount": mnt, "fs": fs, "total": total, "used": total - st.f_bfree * st.f_frsize, "free": free,
            "inode_pct": round(100.0 * (inodes - st.f_ffree) / inodes, 1) if inodes else 0,
        })
    return sorted(out, key=lambda d: d["mount"])


def raid_status():
    arrays, cur = [], None
    for line in read("/proc/mdstat").splitlines():
        m = re.match(r"^(md\w+)\s*:\s*(\w+)\s+(?:\((\w+)\)\s+)?(\w+)?\s*(.*)$", line)
        if m and line.startswith("md"):
            cur = {"name": m.group(1), "state": m.group(2), "level": m.group(4) or "", "members": re.findall(r"(\w+)\[\d+\](\(\w\))?", m.group(5)), "health": "", "progress": ""}
            cur["members"] = [{"dev": a, "flag": b.strip("()")} for a, b in cur["members"]]
            arrays.append(cur)
        elif cur is not None:
            h = re.search(r"\[(\d+)/(\d+)\]\s+\[([U_]+)\]", line)
            if h:
                cur["health"] = h.group(3)
                cur["degraded"] = "_" in h.group(3)
            pr = re.search(r"(resync|recovery|check|reshape)\s*=\s*([\d.]+)%.*?(finish=[\w.]+)?", line)
            if pr:
                cur["progress"] = "%s %s%%" % (pr.group(1), pr.group(2))
    return arrays


def gpu_info(path):
    """what the gpu module recorded (model, method, codecs), or None"""
    try:
        g = json.loads(read(path) or "null")
    except ValueError:
        return None
    if not isinstance(g, dict):
        return None
    return {k: g.get(k) for k in ("model", "vendor", "method", "device", "encode", "decode", "reboot_pending", "other_gpus")}


def env_value(path, key):
    """KEY=value from a shell-style env file written by serverforge (values may be shell-quoted)"""
    import shlex
    for line in (read(path) or "").splitlines():
        if line.startswith(key + "="):
            try:
                parts = shlex.split(line[len(key) + 1:])
            except ValueError:
                return ""
            return parts[0] if parts else ""
    return ""


def links_info(path):
    """the named connections (links module): interface, up/down, IPv4 address; and where apps answer"""
    links = env_value(path, "LINKS")
    if not links:
        return None
    out = []
    for pair in links.split():
        name, _, dev = pair.partition("=")
        state = (read(f"/sys/class/net/{dev}/operstate") or "missing").strip()
        addr = ""
        try:
            r = subprocess.run(["ip", "-4", "-o", "addr", "show", "dev", dev, "scope", "global"], capture_output=True, text=True, timeout=3)
            m = re.search(r"inet (\S+)", r.stdout)
            addr = m.group(1) if m else ""
        except (OSError, subprocess.SubprocessError):
            pass
        out.append({"name": name, "dev": dev, "state": state, "addr": addr})
    exposed = []
    for item in env_value(path, "EXPOSE").split():
        app, _, rest = item.partition("=")
        port, _, on = rest.partition(":")
        exposed.append({"app": app, "port": port, "links": on.split(",") if on else []})
    return {"links": out, "exposed": exposed}


def library_stats(url):
    """the library catalog's numbers (medialib's API on localhost), or None"""
    try:
        with urllib.request.urlopen(url, timeout=2) as r:
            s = json.loads(r.read().decode())
        return {k: s.get(k) for k in ("total", "by_kind", "size_bytes", "hours", "shows", "artists", "albums", "by_resolution", "hdr")}
    except Exception:
        return None


# the media catalog (medialib's API on localhost) through the dashboard: only these routes. Reads
# and writes need a signed-in user; writes are JSON only (see do_POST).
ML_GET = re.compile(r"/api/(wanted|titles|lookup|related|franchise|items)")
ML_POST = re.compile(r"/api/(wanted|titles|titles/\d+|titles/\d+/forget|franchise|import)")
ML_FIELDS = {"query", "kind", "year", "artist", "status", "items", "text"}


def medialib_proxy(stats_url, method, path, query="", body=None):
    base = stats_url.rsplit("/api/", 1)[0]
    req = urllib.request.Request(base + path + ("?" + query if query else ""), method=method,
                                 data=json.dumps(body).encode() if body is not None else None, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            code, data = r.status, json.loads(r.read().decode() or "null")
    except urllib.error.HTTPError as e:
        try:
            code, data = e.code, json.loads(e.read().decode() or "null")
        except ValueError:
            code, data = e.code, {"error": "medialib answered %d" % e.code}
    except (OSError, ValueError):
        return 503, {"error": "the media catalog (medialib) is not answering"}

    def posters(x):   # posters through /api/poster (see poster_fetch)
        if isinstance(x, dict):
            if isinstance(x.get("poster"), str) and x["poster"].startswith("https://"):
                x["poster"] = "/api/poster?u=" + quote(x["poster"], safe="")
            for v in x.values():
                posters(v)
        elif isinstance(x, list):
            for v in x:
                posters(v)
    posters(data)
    return code, data


# posters for the search results: fetched here, so the page needs no outside image hosts (its CSP stays
# 'self') and the browser talks to nobody else. Only these hosts, only images, at most 2 MB, cached.
POSTER_HOSTS = {"image.tmdb.org", "artworks.thetvdb.com", "thetvdb.com", "coverartarchive.org", "archive.org",
                "assets.fanart.tv", "imagecache.lidarr.audio", "imagecache.radarr.video", "imagecache.sonarr.tv"}
POSTER_CACHE = {}
POSTER_LOCK = threading.Lock()


def poster_fetch(url):
    u = urlparse(url)
    host = (u.hostname or "").lower()
    if u.scheme != "https" or not (host in POSTER_HOSTS or any(host.endswith("." + h) for h in ("archive.org",))):
        return None
    # TMDB serves smaller sizes: ask for w185 instead of the original
    if host == "image.tmdb.org":
        url = re.sub(r"/t/p/[^/]+/", "/t/p/w185/", url)
    with POSTER_LOCK:
        if url in POSTER_CACHE:
            return POSTER_CACHE[url]
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "serverforge-dashboard"})
        with urllib.request.urlopen(req, timeout=10) as r:
            ctype = r.headers.get("Content-Type", "").split(";")[0]
            data = r.read(2 * 1024 * 1024 + 1)
        if not ctype.startswith("image/") or len(data) > 2 * 1024 * 1024:
            return None
    except (OSError, ValueError):
        return None
    with POSTER_LOCK:
        if len(POSTER_CACHE) > 300:
            POSTER_CACHE.clear()
        POSTER_CACHE[url] = (ctype, data)
    return ctype, data


def health_problems(directory):
    """the problems sf-health (notify module) is tracking right now"""
    out = []
    try:
        names = sorted(os.listdir(directory))
    except OSError:
        return None
    for n in names:
        if n.startswith("digest-"):
            continue
        lines = (read(os.path.join(directory, n)) or "").splitlines()
        if len(lines) >= 2:
            out.append(lines[1])
    return out


def failed_units():
    try:
        out = subprocess.run(["systemctl", "--failed", "--no-legend", "--plain", "--no-pager"], capture_output=True, text=True, timeout=4).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    return [l.split()[0] for l in out.splitlines() if l.strip()][:20]
