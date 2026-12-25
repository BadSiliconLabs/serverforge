"""serverforge dashboard: Docker (through its socket), tunnels, listening ports and what answers on them (part of app.py, imported by it). Part of serverforge (AGPL-3.0-or-later)."""
# ruff: noqa: F403,F405
from common import *  # noqa: F401,F403
from sysinfo import *  # noqa: F401,F403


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
