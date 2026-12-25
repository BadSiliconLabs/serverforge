#!/usr/bin/env python3
"""serverforge dashboard: a small, read-only, password-protected server overview.

Pure standard library. Shows system load (btop-style), disks and RAID, Docker containers,
and every web service listening on the machine. No page, API or asset (except the login
page and its stylesheet) is served without a valid session.

  app.py --config /etc/serverforge/dashboard/config.json
  printf '%s' 'new-password' | app.py --set-password --auth-file FILE [--user NAME]
  app.py --docker-snapshot --socket /var/run/docker.sock --out /run/serverforge-dash/docker.json

The dashboard itself never touches the Docker socket (that would make it root-equivalent): a
separate, tiny root service (--docker-snapshot) writes the container list to a file it can read.
"""
import argparse
import base64
import hashlib
import hmac
import http.client
import json
import mimetypes
import os
import pwd
import re
import secrets
import socket
import subprocess
import sys
import threading
import time
from collections import deque
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlparse
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = os.path.join(HERE, "static")
HZ = os.sysconf("SC_CLK_TCK")
PAGE = os.sysconf("SC_PAGE_SIZE")
ITERATIONS = 600_000
SESSION_TTL = 12 * 3600
MIN_PASSWORD = 10

# well-known ports -> friendly names (used only when Docker/probing says nothing better)
CATALOG = {
    8096: "Jellyfin", 5055: "Jellyseerr", 8989: "Sonarr", 7878: "Radarr", 8686: "Lidarr",
    9696: "Prowlarr", 6767: "Bazarr", 8080: "qBittorrent", 8085: "SABnzbd", 8191: "FlareSolverr",
    9000: "Portainer", 9443: "Portainer (HTTPS)", 19999: "Netdata", 3000: "Grafana",
    8123: "Home Assistant", 32400: "Plex", 8384: "Syncthing", 81: "Nginx Proxy Manager",
    8081: "Nextcloud", 9980: "Collabora Online", 2283: "Immich", 8000: "Tunarr", 8409: "ErsatzTV",
}
# listeners that talk first (banner) or are never web UIs; never poke them
NO_PROBE = {22, 25, 53, 110, 143, 465, 587, 993, 995, 3306, 5432, 6379, 11211, 27017, 445, 139, 2049}


# ----------------------------------------------------------------------------- passwords

def hash_password(password, salt=None, iterations=ITERATIONS):
    salt = salt or os.urandom(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iterations)
    return {"salt": base64.b64encode(salt).decode(), "hash": base64.b64encode(dk).decode(), "iterations": iterations}


def check_password(password, rec):
    salt = base64.b64decode(rec["salt"])
    dk = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, int(rec["iterations"]))
    return hmac.compare_digest(dk, base64.b64decode(rec["hash"]))


def write_auth(path, user, password):
    if len(password) < MIN_PASSWORD:
        raise SystemExit("password must be at least %d characters" % MIN_PASSWORD)
    rec = hash_password(password)
    rec["user"] = user
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(rec, f)
    os.replace(tmp, path)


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


# ----------------------------------------------------------------------------- docker + ports

class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path, timeout=2.0):
        super().__init__("localhost", timeout=timeout)
        self._path = path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._path)
        self.sock = s


def docker_containers(sock_path):
    if not sock_path or not os.path.exists(sock_path):
        return None
    try:
        c = UnixHTTP(sock_path)
        c.request("GET", "/containers/json?all=1")
        r = c.getresponse()
        if r.status != 200:
            return None
        data = json.loads(r.read().decode())
        c.close()
    except (OSError, ValueError, http.client.HTTPException):
        return None
    out = []
    for x in data:
        ports = sorted({(p.get("IP", ""), p["PublicPort"], p["PrivatePort"]) for p in x.get("Ports", []) if p.get("PublicPort")})
        out.append({
            "name": (x.get("Names") or ["?"])[0].lstrip("/"), "image": x.get("Image", ""), "state": x.get("State", ""),
            "status": x.get("Status", ""), "ports": [{"ip": a, "host": b, "container": c_} for a, b, c_ in ports],
        })
    return sorted(out, key=lambda c: c["name"])


def docker_exec(sock_path, container, cmd, timeout=10.0):
    """Output of CMD run in CONTAINER (Docker's exec API, with a TTY so the output is not multiplexed)."""
    c = UnixHTTP(sock_path, timeout=timeout)
    body = json.dumps({"AttachStdout": True, "AttachStderr": False, "Tty": True, "Cmd": cmd})
    c.request("POST", "/containers/%s/exec" % quote(container), body, {"Content-Type": "application/json"})
    r = c.getresponse()
    if r.status != 201:
        raise OSError("exec create: HTTP %d" % r.status)
    exec_id = json.loads(r.read().decode())["Id"]
    c.close()
    c = UnixHTTP(sock_path, timeout=timeout)
    c.request("POST", "/exec/%s/start" % exec_id, json.dumps({"Detach": False, "Tty": True}), {"Content-Type": "application/json"})
    r = c.getresponse()
    if r.status != 200:
        raise OSError("exec start: HTTP %d" % r.status)
    out = r.read(65536).decode(errors="replace")
    c.close()
    return out


def tunnel_info(sock_path, containers):
    """The media VPN tunnels: up or down, and where they come out (gluetun's control server, which is
    not published: asked from inside the tunnel container)."""
    out = []
    for c in containers or []:
        m = re.match(r"^media-tunnel-(.+?)(-\d+)?$", c["name"])
        if not m:
            continue
        t = {"name": m.group(1), "up": c["state"] == "running" and "(healthy)" in c["status"], "status": c["status"]}
        if c["state"] == "running":
            try:
                raw = docker_exec(sock_path, c["name"], ["wget", "-qO-", "-T", "5", "http://127.0.0.1:8000/v1/publicip/ip"])
                ip = json.loads(raw[raw.find("{"):]) if "{" in raw else {}
                t.update({k: ip.get(k, "") for k in ("public_ip", "country", "city")})
            except (OSError, ValueError, KeyError, http.client.HTTPException):
                pass
        out.append(t)
    return out


def docker_snapshot_read(path, max_age=120, key="containers"):
    """What --docker-snapshot wrote (the container list, or the tunnels); None when missing, stale or unreadable."""
    try:
        if time.time() - os.stat(path).st_mtime > max_age:
            return None
        with open(path) as f:
            return json.load(f).get(key)
    except (OSError, ValueError, AttributeError):
        return None


TUNNEL_EVERY = 300   # seconds between asking the tunnels where they come out


def docker_snapshot_loop(sock_path, out, interval):
    """Runs as its own (root, sandboxed) service: the only code that talks to the Docker socket."""
    tunnels, tunnels_at, seen = None, 0.0, None
    while True:
        data = docker_containers(sock_path)
        # the tunnels every few minutes, and at once when one starts, stops or changes health
        now_seen = sorted((c["name"], c["state"], "(healthy)" in c["status"]) for c in data or [] if c["name"].startswith("media-tunnel-"))
        if time.time() - tunnels_at > TUNNEL_EVERY or now_seen != seen:
            tunnels, tunnels_at, seen = tunnel_info(sock_path, data), time.time(), now_seen
        tmp = out + ".tmp"
        try:
            with open(tmp, "w") as f:
                json.dump({"time": time.time(), "containers": data, "tunnels": tunnels}, f)
            os.replace(tmp, out)
        except OSError as e:
            print("cannot write %s: %s" % (out, e), file=sys.stderr, flush=True)
        time.sleep(interval)


def decode_addr(hexaddr):
    """-> (scope, printable). scope: loopback | all | addr"""
    if len(hexaddr) == 8:
        b = bytes.fromhex(hexaddr)[::-1]
        ip = ".".join(str(x) for x in b)
        if b[0] == 127:
            return "loopback", ip
        if ip == "0.0.0.0":
            return "all", ip
        return "addr", ip
    raw = bytes.fromhex(hexaddr)
    words = [raw[i:i + 4][::-1] for i in range(0, 16, 4)]
    b = b"".join(words)
    if b == b"\0" * 16:
        return "all", "::"
    if b == b"\0" * 15 + b"\x01":
        return "loopback", "::1"
    if b[:12] == b"\0" * 10 + b"\xff\xff":
        if b[12] == 127:
            return "loopback", "127.0.0.1"
        ip4 = ".".join(str(x) for x in b[12:])
        return ("all", ip4) if ip4 == "0.0.0.0" else ("addr", ip4)
    return "addr", ":".join("%02x%02x" % (b[i], b[i + 1]) for i in range(0, 16, 2))


RANK = {"loopback": 0, "addr": 1, "all": 2}


def listening_ports():
    ports = {}
    for fn in ("/proc/net/tcp", "/proc/net/tcp6"):
        for line in read(fn).splitlines()[1:]:
            p = line.split()
            if len(p) < 10 or p[3] != "0A":
                continue
            addr, _, port = p[1].partition(":")
            port = int(port, 16)
            scope, ip = decode_addr(addr)
            cur = ports.get(port)
            if cur is None or RANK[scope] > RANK[cur["scope"]]:
                ports[port] = {"port": port, "scope": scope, "addr": ip, "owner": uid_name(int(p[7]))}
    return ports


def probe_http(host, port):
    """Return None (closed) / {'http': False} / {'http': True, 'status', 'title'}. Never speaks first to talkative services."""
    try:
        s = socket.create_connection((host, port), timeout=0.6)
    except OSError:
        return None
    try:
        s.settimeout(0.25)
        try:
            first = s.recv(64)  # banner services (ssh, smtp, ftp, mysql...) talk first
            if first:
                return {"http": False}
        except socket.timeout:
            pass
        except OSError:
            return {"http": False}
        s.settimeout(0.9)
        s.sendall(b"GET / HTTP/1.0\r\nHost: localhost\r\nUser-Agent: serverforge-dashboard\r\nConnection: close\r\n\r\n")
        data = b""
        while len(data) < 16384:
            ch = s.recv(4096)
            if not ch:
                break
            data += ch
    except OSError:
        pass
    finally:
        s.close()
    if not data.startswith(b"HTTP/"):
        return {"http": False}
    try:
        status = int(data.split(b" ", 2)[1])
    except (ValueError, IndexError):
        status = 0
    text = data.decode("utf-8", "replace")
    m = re.search(r"<title[^>]*>(.*?)</title>", text, re.I | re.S)
    title = re.sub(r"\s+", " ", m.group(1)).strip()[:80] if m else ""
    return {"http": True, "status": status, "title": title}


# ----------------------------------------------------------------------------- collector

class Collector(threading.Thread):
    def __init__(self, cfg):
        super().__init__(daemon=True)
        self.cfg = cfg
        self.lock = threading.Lock()
        self.last_view = 0.0
        self.live = {}
        self.slow = {}
        self.hist = {k: deque(maxlen=120) for k in ("cpu", "mem", "rx", "tx", "dr", "dw")}
        self.prev = None
        self.probe_cache = {}
        self.ncpu = os.cpu_count() or 1

    def touch(self):
        self.last_view = time.time()

    def start_all(self):
        self.start()
        threading.Thread(target=self.run_slow, daemon=True).start()

    def run(self):
        """Live stats. Slow work (port probes, docker, disks) has its own thread, so it never stalls this."""
        # prime the delta-based counters so the very first page load already has data
        try:
            self.sample_live()
            time.sleep(1.0)
            self.sample_live()
        except Exception as e:
            print("collector error: %r" % (e,), file=sys.stderr, flush=True)
        last = time.time()
        while True:
            time.sleep(0.25)
            now = time.time()
            if now - last >= (1.0 if now - self.last_view < 30 else 6.0):
                try:
                    self.sample_live()
                except Exception as e:  # never die; report in the log
                    print("collector error: %r" % (e,), file=sys.stderr, flush=True)
                last = now

    def run_slow(self):
        last = 0.0
        while True:
            now = time.time()
            if now - last >= (10.0 if now - self.last_view < 30 else 60.0):
                try:
                    self.sample_slow()
                except Exception as e:
                    print("collector error (slow): %r" % (e,), file=sys.stderr, flush=True)
                last = time.time()
            time.sleep(0.5)

    def sample_live(self):
        now = time.time()
        cpu, net, dio, procs = parse_cpu_stat(), parse_net_dev(), parse_diskstats(), scan_procs()
        mem = parse_meminfo()
        cur = {"t": now, "cpu": cpu, "net": net, "dio": dio, "procs": procs}
        prev, self.prev = self.prev, cur
        load = read("/proc/loadavg").split()[:3]
        up = float(read("/proc/uptime", "0 0").split()[0])
        if prev is None:
            return
        dt = max(now - prev["t"], 0.001)
        cores, total_pct = [], 0.0
        for k, (tot, busy) in cpu.items():
            ptot, pbusy = prev["cpu"].get(k, (tot, busy))
            pct = 100.0 * (busy - pbusy) / (tot - ptot) if tot > ptot else 0.0
            if k == "cpu":
                total_pct = pct
            else:
                cores.append(round(pct, 1))
        ifaces, rx, tx = [], 0.0, 0.0
        for n, (r, t) in net.items():
            pr, pt = prev["net"].get(n, (r, t))
            rr, tt = max(r - pr, 0) / dt, max(t - pt, 0) / dt
            if n.startswith(SKIP_IF):
                continue
            ifaces.append({"name": n, "rx": rr, "tx": tt, "rx_total": r, "tx_total": t})
            rx += rr
            tx += tt
        disks, dr, dw = [], 0.0, 0.0
        for n, (r, w) in dio.items():
            pr, pw = prev["dio"].get(n, (r, w))
            rr, ww = max(r - pr, 0) / dt, max(w - pw, 0) / dt
            disks.append({"name": n, "read": rr, "write": ww})
            dr += rr
            dw += ww
        plist = []
        for pid, p in procs.items():
            old = prev["procs"].get(pid)
            cpu_pct = 100.0 * (p["ticks"] - old["ticks"]) / (HZ * dt) if old else 0.0
            plist.append((cpu_pct, p))
        top_cpu = sorted(plist, key=lambda x: -x[0])[:25]
        top_mem = sorted(plist, key=lambda x: -x[1]["rss"])[:25]
        seen, rows = set(), []
        for pct, p in top_cpu + top_mem:
            if p["pid"] in seen:
                continue
            seen.add(p["pid"])
            rows.append({"pid": p["pid"], "name": p["name"], "user": p["user"], "cpu": round(pct, 1), "rss": p["rss"], "state": p["state"], "cmd": cmdline(p["pid"])})
        with self.lock:
            for k, v in (("cpu", total_pct), ("mem", 100.0 * mem["used"] / mem["total"] if mem["total"] else 0), ("rx", rx), ("tx", tx), ("dr", dr), ("dw", dw)):
                self.hist[k].append(round(v, 2))
            self.live = {
                "time": now, "uptime": up, "load": [float(x) for x in load], "ncpu": self.ncpu,
                "cpu": {"total": round(total_pct, 1), "cores": cores}, "mem": mem,
                "net": {"rx": rx, "tx": tx, "ifaces": ifaces}, "diskio": {"read": dr, "write": dw, "devices": disks},
                "procs": rows, "nprocs": len(procs), "history": {k: list(v) for k, v in self.hist.items()},
            }

    def web_name(self, port, probe, containers_by_port):
        c = containers_by_port.get(port)
        if c:
            return c
        if port in CATALOG:
            return CATALOG[port]
        if probe and probe.get("title"):
            return probe["title"]
        return ""

    def sample_slow(self):
        tunnels = None
        if self.cfg.get("docker_socket"):
            containers = docker_containers(self.cfg["docker_socket"])
            tunnels = tunnel_info(self.cfg["docker_socket"], containers)
        elif self.cfg.get("docker_snapshot"):
            containers = docker_snapshot_read(self.cfg["docker_snapshot"])
            tunnels = docker_snapshot_read(self.cfg["docker_snapshot"], key="tunnels")
        else:
            containers = None
        by_port = {}
        for c in containers or []:
            for p in c["ports"]:
                by_port.setdefault(p["host"], c["name"])
        listeners = listening_ports()
        names = self.cfg.get("names", {})
        now = time.time()
        services = []
        for port, l in sorted(listeners.items()):
            host = "127.0.0.1" if l["scope"] in ("loopback", "all") else l["addr"]
            probe = None
            if port not in NO_PROBE and port != self.cfg.get("port"):
                cached = self.probe_cache.get(port)
                if cached and now - cached[0] < 120 and cached[2] == l["scope"]:
                    probe = cached[1]
                else:
                    probe = probe_http(host, port)
                    self.probe_cache[port] = (now, probe, l["scope"])
            elif port == self.cfg.get("port"):
                probe = {"http": True, "status": 200, "title": "Server dashboard"}
            services.append({
                "port": port, "scope": l["scope"], "addr": l["addr"], "owner": l["owner"],
                "web": bool(probe and probe.get("http")), "status": (probe or {}).get("status"),
                "name": names.get(str(port)) or self.web_name(port, probe, by_port),
                "title": (probe or {}).get("title", ""),
            })
        with self.lock:
            self.slow = {
                "info": {
                    "hostname": socket.gethostname(), "os": os_pretty(), "kernel": os.uname().release, "arch": os.uname().machine,
                    "cpu_model": cpu_model(), "ncpu": self.ncpu, "ips": human_ip_list(),
                },
                "disks": disk_usage(), "raid": raid_status(), "temps": read_temps(), "failed_units": failed_units(),
                "docker": containers, "services": services, "links": self.cfg.get("links", []),
                "gpu": gpu_info(self.cfg.get("gpu_json", "/etc/serverforge/gpu/gpu.json")),
                "network": links_info(self.cfg.get("links_env", "/etc/serverforge/links/links.env")),
                "library": library_stats(self.cfg.get("medialib_url", "http://127.0.0.1:8787/api/stats")),
                "problems": health_problems(self.cfg.get("health_dir", "/var/lib/serverforge/health")),
                "tunnels": tunnels,
                "access": {
                    "ssh_user": self.cfg.get("ssh_user", "admin"), "ssh_port": self.cfg.get("ssh_port", 22),
                    "public_host": self.cfg.get("public_host", ""), "dashboard_port": self.cfg.get("port"),
                },
                "generated": now,
            }


# ----------------------------------------------------------------------------- web server

class State:
    cfg = {}
    auth = {}
    auth_path = ""
    collector = None
    sessions = {}
    fails = {}
    lock = threading.Lock()
    # each password check costs ~0.5 s of CPU on purpose; never run many at once (no CPU exhaustion)
    login_slots = threading.BoundedSemaphore(2)


def load_auth():
    try:
        with open(State.auth_path) as f:
            State.auth = json.load(f)
    except (OSError, ValueError):
        State.auth = {}


class Handler(BaseHTTPRequestHandler):
    server_version = "sfdash"
    sys_version = ""
    protocol_version = "HTTP/1.1"
    timeout = 30  # a silent or stuck client gives its thread back after this many seconds

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.client_ip(), fmt % args if args else fmt))

    def log_request(self, code="-", size="-"):
        # the page polls every few seconds: log only what is worth reading
        try:
            status = int(code)
        except (TypeError, ValueError):
            status = 0
        path = urlparse(getattr(self, "path", "")).path
        if status and status < 400 and (path.startswith(("/api/", "/static/")) or path == "/healthz"):
            return
        BaseHTTPRequestHandler.log_request(self, code, size)

    # --- helpers
    def via_proxy(self):
        """Did this request come through our own Caddy site? Only then are X-Forwarded-* believed.
        Caddy adds a secret header; anything else on this machine (an SSH tunnel, a local user, a
        host-network container) also connects from 127.0.0.1 but cannot know the secret."""
        secret = State.cfg.get("proxy_secret") or ""
        if not (State.cfg.get("trust_proxy") and secret):
            return False
        if self.client_address[0] not in ("127.0.0.1", "::1", "::ffff:127.0.0.1"):
            return False
        return hmac.compare_digest((self.headers.get("X-Serverforge-Proxy") or "").encode(), secret.encode())

    def client_ip(self):
        if self.via_proxy():
            xff = self.headers.get("X-Forwarded-For", "")
            if xff:
                return xff.split(",")[-1].strip()
        return self.client_address[0]

    def is_https(self):
        return self.via_proxy() and self.headers.get("X-Forwarded-Proto", "").lower() == "https"

    def host_ok(self):
        """DNS-rebinding guard: a page on another site must not reach us through a tunnel to localhost."""
        allowed = State.cfg.get("allowed_hosts") or []
        host = (self.headers.get("Host") or "").strip().lower()
        if not allowed or not host:
            return True
        if host.startswith("["):
            name = host[1:host.find("]")] if "]" in host else host
        else:
            name = host.rsplit(":", 1)[0] if host.count(":") == 1 else host
        return name in allowed

    def send_bytes(self, code, body, ctype, extra=None, cache="no-store"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        for k, v in (extra or []):
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_json(self, obj, code=200):
        self.send_bytes(code, json.dumps(obj).encode(), "application/json")

    def redirect(self, where, extra=None):
        self.send_bytes(303, b"", "text/plain", [("Location", where)] + (extra or []))

    def session_user(self):
        c = SimpleCookie(self.headers.get("Cookie", ""))
        tok = c.get("sfd_session")
        if not tok:
            return None
        with State.lock:
            exp = State.sessions.get(tok.value)
            if exp and exp > time.time():
                return State.auth.get("user")
            State.sessions.pop(tok.value, None)
        return None

    def cookie(self, value, max_age):
        flags = "HttpOnly; SameSite=Strict; Path=/; Max-Age=%d" % max_age
        if self.is_https():
            flags += "; Secure"
        return ("Set-Cookie", "sfd_session=%s; %s" % (value, flags))

    def static(self, rel, public=False):
        rel = rel.lstrip("/")
        full = os.path.realpath(os.path.join(STATIC, rel))
        if not full.startswith(os.path.realpath(STATIC) + os.sep) or not os.path.isfile(full):
            return self.send_bytes(404, b"not found", "text/plain")
        ctype = mimetypes.guess_type(full)[0] or "application/octet-stream"
        with open(full, "rb") as f:
            self.send_bytes(200, f.read(), ctype + ("; charset=utf-8" if ctype.startswith("text/") or "javascript" in ctype else ""), cache="no-cache")

    def login_page(self, error="", code=200):
        with open(os.path.join(STATIC, "login.html"), "rb") as f:
            html = f.read().decode()
        title = State.cfg.get("title", "Server")
        html = html.replace("{{ERROR}}", error).replace("{{TITLE}}", re_escape_html(title))
        self.send_bytes(code, html.encode(), "text/html; charset=utf-8")

    # --- routes
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = urlparse(self.path).path
        if not self.host_ok():
            return self.send_bytes(400, b"unexpected Host header", "text/plain")
        if path == "/healthz":
            return self.send_bytes(200, b"ok", "text/plain")
        if path == "/login":
            if self.session_user():
                return self.redirect("/")
            return self.login_page()
        if path == "/static/style.css":
            return self.static("style.css", public=True)
        if path == "/static/anvil.svg":   # the logo on the sign-in page
            return self.static("anvil.svg", public=True)
        if not self.session_user():
            if path.startswith("/api/"):
                return self.send_json({"error": "unauthorized"}, 401)
            return self.redirect("/login")
        State.collector.touch()
        if path in ("/", "/index.html"):
            return self.static("index.html")
        if path.startswith("/static/"):
            return self.static(path[len("/static/"):])
        if path == "/api/live":
            with State.collector.lock:
                data = dict(State.collector.live)
            return self.send_json(data)
        if path == "/api/slow":
            with State.collector.lock:
                data = dict(State.collector.slow)
            return self.send_json(data)
        if path == "/api/me":
            return self.send_json({"user": State.auth.get("user"), "title": State.cfg.get("title", "Server")})
        if path == "/api/library":   # your files (medialib's /api/items), by kind
            q = {k: v[0] for k, v in parse_qs(urlparse(self.path).query).items()}
            kind = {"movie": "movie", "show": "episode", "album": "track"}.get(q.get("kind", ""), "")
            code, data = medialib_proxy(State.cfg.get("medialib_url", "http://127.0.0.1:8787/api/stats"), "GET", "/api/items",
                                        urllib.parse.urlencode({"q": q.get("q", "")[:200], "kind": kind, "limit": 200}))
            return self.send_json(data, code)
        if ML_GET.fullmatch(path):
            code, data = medialib_proxy(State.cfg.get("medialib_url", "http://127.0.0.1:8787/api/stats"), "GET", path, urlparse(self.path).query[:1000])
            return self.send_json(data, code)
        if path == "/api/poster":
            got = poster_fetch(parse_qs(urlparse(self.path).query).get("u", [""])[0])
            if not got:
                return self.send_bytes(404, b"no such poster", "text/plain")
            return self.send_bytes(200, got[1], got[0], cache="private, max-age=86400")
        return self.send_bytes(404, b"not found", "text/plain")

    def do_POST(self):
        path = urlparse(self.path).path
        if not self.host_ok():
            return self.send_bytes(400, b"unexpected Host header", "text/plain")
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = -1
        if length < 0 or length > ((2 << 20) if path == "/api/import" else 65536 if ML_POST.fullmatch(path) else 4096):
            self.close_connection = True
            return self.send_bytes(413, b"bad or too large request body", "text/plain")
        body = self.rfile.read(length).decode("utf-8", "replace")
        if path == "/logout":
            c = SimpleCookie(self.headers.get("Cookie", ""))
            if "sfd_session" in c:
                with State.lock:
                    State.sessions.pop(c["sfd_session"].value, None)
            return self.redirect("/login", [self.cookie("", 0)])
        if ML_POST.fullmatch(path):
            # signed in, and JSON only: a page on another site can neither send the session cookie
            # (SameSite=Strict) nor a JSON request without the browser asking this server first
            if not self.session_user():
                return self.send_json({"error": "unauthorized"}, 401)
            if (self.headers.get("Content-Type") or "").split(";")[0].strip() != "application/json":
                return self.send_json({"error": "JSON only"}, 415)
            try:
                d = json.loads(body or "{}")
                entry = {k: v for k, v in d.items() if k in ML_FIELDS and v not in (None, "")}
            except (ValueError, AttributeError):
                return self.send_json({"error": "bad JSON"}, 400)
            code, data = medialib_proxy(State.cfg.get("medialib_url", "http://127.0.0.1:8787/api/stats"), "POST", path, body=entry)
            return self.send_json(data, code)
        if path != "/login":
            return self.send_bytes(404, b"not found", "text/plain")
        ip = self.client_ip()
        now = time.time()
        with State.lock:
            if len(State.fails) > 5000:  # many addresses: forget the ones that went quiet
                State.fails = {k: v for k, v in State.fails.items() if v and now - v[-1] < 600}
            recent = [t for t in State.fails.get(ip, []) if now - t < 600]
            if len(recent) >= 5:
                State.fails[ip] = recent
                wait = int(600 - (now - recent[0]))
                self.send_bytes(429, b"Too many failed attempts. Try again later.", "text/plain", [("Retry-After", str(max(wait, 1)))])
                return
            # count the attempt before checking it, so parallel guesses cannot slip past the limit
            recent.append(now)
            State.fails[ip] = recent
        form = parse_qs(body)
        user = (form.get("username") or [""])[0]
        pw = (form.get("password") or [""])[0]
        rec = State.auth
        good = False
        if not State.login_slots.acquire(timeout=10):
            return self.send_bytes(503, b"Busy, try again in a moment.", "text/plain", [("Retry-After", "5")])
        try:
            if rec:
                ok_pw = check_password(pw, rec)  # always hash, so timing does not reveal valid usernames
                good = ok_pw and hmac.compare_digest(user.encode(), str(rec.get("user", "")).encode())
        finally:
            State.login_slots.release()
        if not good:
            time.sleep(1.0)
            sys.stderr.write("login failed from %s\n" % ip)
            return self.login_page("Wrong username or password.", 401)
        tok = secrets.token_urlsafe(32)
        with State.lock:
            State.fails.pop(ip, None)
            State.sessions[tok] = time.time() + SESSION_TTL
            for k in [k for k, v in State.sessions.items() if v < time.time()]:
                State.sessions.pop(k, None)
        sys.stderr.write("login ok from %s\n" % ip)
        return self.redirect("/", [self.cookie(tok, SESSION_TTL)])


def re_escape_html(s):
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config")
    ap.add_argument("--set-password", action="store_true", help="read a new password from stdin and store its hash")
    ap.add_argument("--check-password", action="store_true", help="exit 0 if the stdin password matches --auth-file/--user")
    ap.add_argument("--auth-file")
    ap.add_argument("--user", default="admin")
    ap.add_argument("--docker-snapshot", action="store_true", help="write the Docker container list to --out every --interval s")
    ap.add_argument("--socket", default="/var/run/docker.sock")
    ap.add_argument("--out", default="/run/serverforge-dash/docker.json")
    ap.add_argument("--interval", type=float, default=10.0)
    a = ap.parse_args()

    if a.docker_snapshot:
        docker_snapshot_loop(a.socket, a.out, max(a.interval, 2.0))
        return

    if a.check_password:
        try:
            with open(a.auth_file) as f:
                rec = json.load(f)
            pw = sys.stdin.read().rstrip("\r\n")
            sys.exit(0 if check_password(pw, rec) and rec.get("user") == a.user else 1)
        except (OSError, ValueError, KeyError, TypeError):
            sys.exit(1)

    if a.set_password:
        if not a.auth_file:
            ap.error("--auth-file is required")
        pw = sys.stdin.read().rstrip("\r\n")
        write_auth(a.auth_file, a.user, pw)
        print("password stored for user %r" % a.user)
        return

    if not a.config:
        ap.error("--config is required")
    with open(a.config) as f:
        State.cfg = json.load(f)
    State.auth_path = State.cfg["auth_file"]
    load_auth()
    if not State.auth:
        sys.exit("no credentials in %s; run with --set-password first" % State.auth_path)
    bind, port = State.cfg.get("bind", "127.0.0.1"), int(State.cfg.get("port", 8880))

    class Server(ThreadingHTTPServer):
        daemon_threads = True
        address_family = socket.AF_INET6 if ":" in bind else socket.AF_INET
        slots = threading.BoundedSemaphore(64)  # open connections at once; more are dropped, not queued

        def process_request(self, request, client_address):
            if not self.slots.acquire(blocking=False):
                self.shutdown_request(request)
                return
            try:
                super().process_request(request, client_address)
            except Exception:
                self.slots.release()
                raise

        def process_request_thread(self, request, client_address):
            try:
                super().process_request_thread(request, client_address)
            finally:
                self.slots.release()

    srv = Server((bind.strip("[]"), port), Handler)
    # start sampling only now that our own port is open, so the first service scan includes it
    State.collector = Collector(State.cfg)
    State.collector.start_all()
    print("serverforge dashboard listening on %s:%d" % (bind, port), flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
