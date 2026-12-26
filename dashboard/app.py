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
mimetypes.add_type("font/ttf", ".ttf")
mimetypes.add_type("application/manifest+json", ".webmanifest")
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

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # its parts, next to it
from common import *  # noqa: E402,F401,F403  (constants)
from sysinfo import *  # noqa: E402,F401,F403
from dockerinfo import *  # noqa: E402,F401,F403
from gpuload import gpu_load_read, gpu_snapshot_loop  # noqa: E402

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
                "gpu_load": gpu_load_read(self.cfg["gpu_snapshot"]) if self.cfg.get("gpu_snapshot") else None,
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
        # form-action also covers where a form is redirected: Sign out may end at the single sign-on's sign-out page
        sso_out = re.match(r"https://[^/\s]+", State.cfg.get("sso_logout") or "")
        self.send_header("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; "
                         "form-action 'self'" + (" " + sso_out.group(0) if sso_out else ""))
        for k, v in (extra or []):
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_json(self, obj, code=200):
        self.send_bytes(code, json.dumps(obj).encode(), "application/json")

    def redirect(self, where, extra=None):
        self.send_bytes(303, b"", "text/plain", [("Location", where)] + (extra or []))

    def sso_user(self):
        """DASH_AUTH=sso: the user Authelia signed in, as Caddy's guarded home site hands it on (Remote-User), believed
        only with that site's own secret: the public site, an SSH tunnel or a local process cannot know it"""
        secret = State.cfg.get("sso_secret") or ""
        if not secret or self.client_address[0] not in ("127.0.0.1", "::1", "::ffff:127.0.0.1"):
            return None
        if not hmac.compare_digest((self.headers.get("X-Serverforge-SSO") or "").encode(), secret.encode()):
            return None
        user = (self.headers.get("Remote-User") or "").strip()
        return user if re.fullmatch(r"[A-Za-z0-9._@-]{1,64}", user) else None

    def session_user(self):
        sso = self.sso_user()
        if sso:
            return sso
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
        if path in PUBLIC_STATIC:   # the sign-in page's style, logo and font; what installing on a phone needs
            return self.static(path[len("/static/"):], public=True)
        if path == "/sw.js":        # the offline page's worker, served from / so that it looks after the whole site
            return self.static("sw.js", public=True)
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
        if path == "/api/audit":     # what was done from here, newest first
            return self.send_json({"entries": audit_read(), "enabled": bool(State.cfg.get("audit_file"))})
        if path == "/api/me":
            return self.send_json({"user": self.session_user(), "title": State.cfg.get("title", "Server"), "sso": bool(self.sso_user())})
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
            if self.session_user():
                audit(self.session_user(), self.client_ip(), "signed out")
            c = SimpleCookie(self.headers.get("Cookie", ""))
            if "sfd_session" in c:
                with State.lock:
                    State.sessions.pop(c["sfd_session"].value, None)
            if self.sso_user() and State.cfg.get("sso_logout"):   # the single sign-on's own sign-out (all its apps)
                return self.redirect(State.cfg["sso_logout"], [self.cookie("", 0)])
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
            what = {"wanted": "requested", "titles": "noted", "franchise": "requested a franchise", "import": "imported a list"}.get(path.split("/")[2], path)
            if path.endswith("/forget"):
                what = "forgot"
            elif re.fullmatch(r"/api/titles/\d+", path):
                what = "changed a title"
            detail = " ".join(str(entry.get(k)) for k in ("query", "artist", "kind", "year", "status") if entry.get(k)) or path
            if isinstance(entry.get("items"), list):
                detail = f"{len(entry['items'])} titles: " + ", ".join(str(i.get("query", "")) for i in entry["items"][:5] if isinstance(i, dict))
            if path == "/api/import":
                detail = f"{len(str(entry.get('text', '')).splitlines())} lines" + (f" as {entry.get('status')}" if entry.get("status") else "")
            audit(self.session_user(), self.client_ip(), what, detail + ("" if code < 400 else f" (failed: {code})"))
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
            audit(user[:40], ip, "sign-in failed")
            return self.login_page("Wrong username or password.", 401)
        tok = secrets.token_urlsafe(32)
        with State.lock:
            State.fails.pop(ip, None)
            State.sessions[tok] = time.time() + SESSION_TTL
            for k in [k for k, v in State.sessions.items() if v < time.time()]:
                State.sessions.pop(k, None)
        sys.stderr.write("login ok from %s\n" % ip)
        audit(user, ip, "signed in")
        return self.redirect("/", [self.cookie(tok, SESSION_TTL)])


def audit(user, ip, action, detail=""):
    """what was done from the dashboard: one JSON line in audit_file (its state directory), the newest ~2000 kept"""
    path = State.cfg.get("audit_file")
    if not path:
        return
    rec = {"at": round(time.time()), "user": user or "", "ip": ip or "", "action": action[:40], "detail": str(detail)[:300]}
    try:
        with State.lock:
            with os.fdopen(os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600), "a", encoding="utf-8") as f:
                f.write(json.dumps(rec) + "\n")
            if os.path.getsize(path) > 1024 * 1024:      # keep it small: the newest lines only
                lines = open(path, encoding="utf-8").read().splitlines()[-2000:]
                tmp = path + ".tmp"
                with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as f:
                    f.write("\n".join(lines) + "\n")
                os.replace(tmp, path)
    except OSError as e:
        sys.stderr.write("audit: cannot write %s: %s\n" % (path, e))


def audit_read(n=200):
    path = State.cfg.get("audit_file")
    try:
        lines = open(path, encoding="utf-8").read().splitlines()[-n:] if path else []
    except OSError:
        lines = []
    out = []
    for line in reversed(lines):
        try:
            out.append(json.loads(line))
        except ValueError:
            pass
    return out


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
    ap.add_argument("--gpu-snapshot", action="store_true", help="write how busy the GPU is to --out every --interval s (root)")
    ap.add_argument("--gpu-json", default="/etc/serverforge/gpu/gpu.json")
    ap.add_argument("--gpu-tool", help="intel_gpu_top or nvidia-smi to use (tests)")
    a = ap.parse_args()

    if a.gpu_snapshot:
        gpu_snapshot_loop(a.gpu_json, a.out, max(a.interval, 1.0), a.gpu_tool)
        return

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
