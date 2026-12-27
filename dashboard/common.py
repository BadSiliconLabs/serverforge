"""serverforge dashboard: shared imports and constants (part of app.py, imported by it). Part of serverforge (AGPL-3.0-or-later)."""
# ruff: noqa: F401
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
# served without signing in: the sign-in page's logo and font, and what installing on a phone needs (nothing private)
PUBLIC_STATIC = {"/static/" + f for f in ("style.css", "anvil.svg", "space-grotesk.ttf", "manifest.webmanifest", "icon-192.png",
                                          "icon-512.png", "icon-maskable-512.png", "apple-touch-icon.png", "offline.html")}
HZ = os.sysconf("SC_CLK_TCK")
PAGE = os.sysconf("SC_PAGE_SIZE")
ITERATIONS = 600_000
SESSION_TTL = 12 * 3600
MIN_PASSWORD = 10

# well-known ports -> friendly names (used only when Docker/probing says nothing better)
CATALOG = {
    8096: "Jellyfin", 5055: "Jellyseerr", 3003: "Jellystat", 8989: "Sonarr", 7878: "Radarr", 8686: "Lidarr",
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
