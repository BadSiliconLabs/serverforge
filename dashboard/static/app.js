"use strict";
// serverforge dashboard. Every dynamic text goes in with textContent / DOM APIs (never innerHTML).
const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text !== undefined && text !== null) e.textContent = text; return e; };
const clear = (n) => { while (n.firstChild) n.removeChild(n.firstChild); };
const icon = (name) => { const s = document.createElementNS("http://www.w3.org/2000/svg", "svg"), u = document.createElementNS("http://www.w3.org/2000/svg", "use"); u.setAttribute("href", "#i-" + name); s.append(u); return s; };
const css = (v) => getComputedStyle(document.documentElement).getPropertyValue(v).trim();

const KB = 1024;
function bytes(n) { if (!isFinite(n)) return "–"; const u = ["B", "KB", "MB", "GB", "TB", "PB"]; let i = 0; while (n >= KB && i < u.length - 1) { n /= KB; i++; } return (n >= 100 || i === 0 ? n.toFixed(0) : n.toFixed(1)) + " " + u[i]; }
const rate = (n) => bytes(n) + "/s";
function uptime(s) { const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60); return d ? d + "d " + h + "h" : h ? h + "h " + m + "m" : m + "m"; }
const tone = (p) => p >= 90 ? "c-bad" : p >= 75 ? "c-warn" : "c-ok";

let sortBy = "cpu", filter = "", slow = {}, live = {}, view = "overview";

// ---------------------------------------------------------------- views (#overview, #media, #apps, #system)
const VIEWS = ["overview", "media", "apps", "system"];
function show(v) {
  if (!VIEWS.includes(v) || (v === "media" && slow.info && !slow.library)) v = "overview";
  view = v;
  VIEWS.forEach((x) => { $("v-" + x).hidden = x !== v; });
  document.querySelectorAll(".nav a").forEach((a) => { if (a.dataset.view === v) a.setAttribute("aria-current", "page"); else a.removeAttribute("aria-current"); });
  try { localStorage.setItem("sf-view", v); } catch (e) { /* private mode */ }
  if (v === "media" && !mStarted) { mStarted = true; setTab(mTab); }
  if (live.cpu) renderLive(live);
  if (slow.info) renderSlow(slow);
  if (v === "system") loadAudit();
  window.scrollTo(0, 0);
}

// what was done from the dashboard (sign-ins, requests), newest first
async function loadAudit() {
  let d;
  try { d = await get("/api/audit"); } catch (e) { return; }
  const tb = document.querySelector("#atable tbody"); clear(tb);
  const when = (t) => { const x = new Date(t * 1000); return x.toLocaleDateString(undefined, { month: "short", day: "numeric" }) + " " + x.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" }); };
  (d.entries || []).slice(0, 100).forEach((e) => {
    const tr = el("tr"), what = el("td", e.action === "sign-in failed" ? "warn-text" : "");
    what.append(el("strong", "", e.action), document.createTextNode(e.detail ? " " + e.detail : ""));
    tr.append(el("td", "", when(e.at)), el("td", "", e.user || "–"), what, el("td", "muted hide-sm", e.ip || ""));
    tb.append(tr);
  });
  $("audit-empty").hidden = (d.entries || []).length > 0;
  $("audit-sum").textContent = d.enabled ? (d.entries || []).length + " recent" : "not kept on this server";
}
window.addEventListener("hashchange", () => show(location.hash.slice(1)));

// ---------------------------------------------------------------- graphs (sharp at any size, theme colours)
function spark(canvas, series, opts = {}) {
  const dpr = window.devicePixelRatio || 1, w = canvas.clientWidth, h = canvas.clientHeight;
  if (!w || !h) return;
  if (canvas.width !== Math.round(w * dpr) || canvas.height !== Math.round(h * dpr)) { canvas.width = Math.round(w * dpr); canvas.height = Math.round(h * dpr); }
  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, w, h);
  if (opts.grid) {
    ctx.strokeStyle = css("--line"); ctx.lineWidth = 1;
    for (let i = 1; i < 4; i++) { const y = Math.round(h * i / 4) + .5; ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(w, y); ctx.stroke(); }
  }
  const max = opts.max || Math.max(1, ...series.flatMap((s) => s.data || [])) * 1.15;
  series.forEach((s) => {
    const d = s.data || []; if (d.length < 2) return;
    const color = css(s.color), step = w / (Math.max(d.length, opts.fill ? 2 : (opts.points || 120)) - 1);
    ctx.beginPath();
    d.forEach((v, i) => { const x = w - (d.length - 1 - i) * step, y = h - Math.min(v / max, 1) * (h - 3) - 1.5; i ? ctx.lineTo(x, y) : ctx.moveTo(x, y); });
    ctx.strokeStyle = color; ctx.lineWidth = opts.thin ? 1.5 : 2; ctx.lineJoin = "round"; ctx.stroke();
    ctx.lineTo(w, h); ctx.lineTo(w - (d.length - 1) * step, h); ctx.closePath();
    const g = ctx.createLinearGradient(0, 0, 0, h); g.addColorStop(0, color + "40"); g.addColorStop(1, color + "00");
    ctx.fillStyle = g; ctx.fill();
  });
  if (opts.label) { ctx.fillStyle = css("--faint"); ctx.font = "11px ui-sans-serif,system-ui,sans-serif"; ctx.fillText(opts.label(max), 4, 12); }
}
function barRow(label, right, segs) {
  const row = el("div", "bar-row"), top = el("div", "bar-label");
  top.append(el("span", "", label), el("span", "", right));
  const bar = el("div", "bar");
  segs.forEach((s) => { const i = el("i", s.cls); i.style.width = Math.max(0, Math.min(100, s.pct)) + "%"; bar.append(i); });
  row.append(top, bar); return row;
}

// a ring gauge (as in the app): the open ring filled to pct, warn from 75%, bad from 90%
function ring(id, pct) {
  const p = Math.max(0, Math.min(100, pct || 0)), r = $("r-" + id);
  r.querySelector(".val").setAttribute("stroke-dasharray", p.toFixed(1) + " 100");
  r.setAttribute("class", "ring" + (p >= 90 ? " bad" : p >= 75 ? " warn" : ""));
  $("t-" + id).textContent = p.toFixed(0) + "%";
}

// ---------------------------------------------------------------- live numbers (every 1.5 s)
function renderLive(d) {
  if (!d.cpu) return;
  const m = d.mem, mp = m.total ? 100 * m.used / m.total : 0;
  ring("cpu", d.cpu.total);
  $("t-cpu-sub").textContent = d.ncpu + " cores · load " + d.load[0].toFixed(2);
  ring("mem", mp);
  $("t-mem-sub").textContent = bytes(m.used) + " of " + bytes(m.total);
  const tn = $("t-net"); clear(tn); tn.append(el("span", "", "↓ " + rate(d.net.rx)), el("span", "", "↑ " + rate(d.net.tx)));
  $("t-net-sub").textContent = "down · up, now";
  if (view === "overview") {
    spark($("g-cpu-mini"), [{ data: d.history.cpu, color: "--chart-cpu" }], { max: 100, fill: true, thin: true });
    spark($("g-mem-mini"), [{ data: d.history.mem, color: "--chart-mem" }], { max: 100, fill: true, thin: true });
    spark($("g-net-mini"), [{ data: d.history.rx, color: "--chart-net-in" }, { data: d.history.tx, color: "--chart-net-out" }], { fill: true, thin: true });
  }
  $("health").title = "up " + uptime(d.uptime);
  if (slow.info) $("hero-line").textContent = slow.info.os + " · up " + uptime(d.uptime);
  if (view !== "system") return;
  $("cpu-sum").textContent = d.cpu.total.toFixed(0) + "% of " + d.ncpu + " cores";
  spark($("g-cpu"), [{ data: d.history.cpu, color: "--chart-cpu" }, { data: d.history.mem, color: "--chart-mem" }], { max: 100, grid: true });
  $("loadline").textContent = "load " + d.load.map((x) => x.toFixed(2)).join(" · ") + " · " + d.nprocs + " processes · up " + uptime(d.uptime);
  const cores = $("cores"); clear(cores);
  d.cpu.cores.forEach((p, i) => cores.append(barRow("cpu" + i, p.toFixed(0) + "%", [{ pct: p, cls: tone(p) }])));
  const pct = (x) => m.total ? 100 * x / m.total : 0, mb = $("mem-bars"); clear(mb);
  mb.append(barRow("RAM", bytes(m.used) + " / " + bytes(m.total), [{ pct: pct(m.used), cls: tone(pct(m.used)) }, { pct: pct(m.cached), cls: "c-mute" }]));
  if (m.swap_total) mb.append(barRow("Swap", bytes(m.swap_used) + " / " + bytes(m.swap_total), [{ pct: 100 * m.swap_used / m.swap_total, cls: "c-blue" }]));
  $("mem-sum").textContent = bytes(m.available) + " free";
  $("net-sum").textContent = "↓ " + rate(d.net.rx) + " · ↑ " + rate(d.net.tx);
  spark($("g-net"), [{ data: d.history.rx, color: "--chart-net-in" }, { data: d.history.tx, color: "--chart-net-out" }], { grid: true, label: (mx) => "peak " + rate(mx) });
  $("io-sum").textContent = "read " + rate(d.diskio.read) + " · write " + rate(d.diskio.write);
  spark($("g-io"), [{ data: d.history.dr, color: "--chart-io-read" }, { data: d.history.dw, color: "--chart-io-write" }], { grid: true, label: (mx) => "peak " + rate(mx) });
  renderProcs(d);
}

function renderProcs(d) {
  const rows = (d.procs || []).filter((p) => !filter || (p.name + " " + p.user + " " + p.cmd + " " + p.pid).toLowerCase().includes(filter));
  rows.sort((a, b) => sortBy === "cpu" ? b.cpu - a.cpu : b.rss - a.rss);
  const body = $("ptable").tBodies[0]; clear(body);
  rows.slice(0, 25).forEach((p) => {
    const tr = el("tr");
    [[p.pid, ""], [p.name, ""], [p.user, "hide-sm"], [p.cpu.toFixed(1), "num"], [bytes(p.rss), "num"], [p.cmd, "muted hide-sm"]].forEach(([t, c]) => tr.append(el("td", c, String(t))));
    body.append(tr);
  });
  $("pcount").textContent = "Top " + Math.min(25, rows.length) + " of " + d.nprocs + " · CPU is per core, like top";
}

// ---------------------------------------------------------------- the slower picture (every 10 s)
const host = location.hostname, viaLocal = ["127.0.0.1", "localhost", "[::1]"].includes(host);
// opened through a proxy (HTTPS on the default port, by name: a domain, a Cloudflare link): that name only
// leads to the dashboard, so the other apps' links use the server's own address (they work at home)
const viaProxy = !viaLocal && location.protocol === "https:" && !location.port && !/^\d+\.\d+\.\d+\.\d+$/.test(host);
const isPrivate = (ip) => /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(ip);

function tunnelCmd() {
  const a = slow.access || {}, loop = (slow.services || []).filter((s) => s.scope === "loopback" && s.web).map((s) => s.port);
  if (a.dashboard_port && !loop.includes(a.dashboard_port)) loop.push(a.dashboard_port);
  const target = (viaLocal || viaProxy ? (a.public_host || "<server-ip>") : host);
  return "ssh -N " + loop.map((p) => "-L " + p + ":127.0.0.1:" + p).join(" ") + " -p " + (a.ssh_port || 22) + " " + (a.ssh_user || "admin") + "@" + target;
}
// a container name ("media-radarr-1") or a page title, as people say it ("Radarr")
const NICE = { jellyseerr: "Jellyseerr", adguard: "AdGuard Home", vaultwarden: "Vaultwarden", audiobookshelf: "Audiobookshelf", qbittorrent: "qBittorrent", sabnzbd: "SABnzbd", authelia: "Authelia", forgejo: "Forgejo", paperless: "Paperless", syncthing: "Syncthing", portainer: "Portainer", navidrome: "Navidrome", jellyfin: "Jellyfin" };
function appName(s) {
  let n = s.name || s.title || "";
  const tun = /-tunnel-([a-z0-9-]+?)-\d+$/.exec(n);
  if (tun) return "VPN tunnel " + tun[1];
  if (/^Caddy works/.test(n)) return "Caddy";
  const m = /^(?:[a-z0-9]+-)?([a-z0-9]+?)(?:-tunnel-[a-z0-9]+)?-\d+$/.exec(n);
  if (m) n = m[1];
  if (/^tunnel/.test(n)) n = "VPN tunnel";
  if (NICE[n.toLowerCase()]) return NICE[n.toLowerCase()];
  if (!n || /^Port \d+$/.test(n)) return "Port " + s.port;
  return /^[a-z]/.test(n) ? n.charAt(0).toUpperCase() + n.slice(1) : n;
}
function appUrl(s) {
  const homeIp = ((slow.info || {}).ips || []).find(isPrivate) || ((slow.info || {}).ips || [])[0] || host;
  const where = s.scope === "loopback" ? "127.0.0.1" : (s.scope === "addr" && /^\d+\.\d+\.\d+\.\d+$/.test(s.addr) ? s.addr : (viaProxy ? homeIp : host));
  return { url: "http://" + where + ":" + s.port + "/", where, reachable: s.scope !== "loopback" || viaLocal };
}
// a round tinted initial in the app's colour (design/tokens.json "app"), as the app's tiles have
function bubble(name) {
  const key = name.toLowerCase().replace(/[^a-z].*$/, ""), b = el("span", "bubble", (name.match(/[A-Za-z0-9]/) || ["?"])[0].toUpperCase());
  b.style.setProperty("--c", css("--app-" + key) || css("--ember-2"));
  return b;
}
function serviceCard(s) {
  const { url, where, reachable } = appUrl(s);
  const node = reachable ? el("a", "card") : el("div", "card off");
  if (reachable) { node.href = url; node.target = "_blank"; node.rel = "noopener noreferrer"; }
  const name = appName(s), t = el("div", "title");
  t.append(bubble(name), document.createTextNode(name));
  const sub = el("div", "sub");
  sub.append(el("span", "dot" + (s.status && s.status >= 500 ? " bad" : "")), el("span", "", ":" + s.port));
  if (s.scope === "loopback") sub.append(el("span", "tag local", "this server only"));
  else if (viaProxy) sub.append(el("span", "tag home", "at home"));
  else sub.append(el("span", "tag net", "network"));
  node.append(t, sub);
  if (!reachable) node.title = "Listens on the server only. Copy the SSH tunnel command, run it on your computer, then open http://127.0.0.1:" + s.port;
  else if (viaProxy && s.scope !== "loopback") node.title = "You opened the dashboard through " + host + ", which only leads to the dashboard. This app answers at " + where + ":" + s.port + " on your home network (or through a VPN / the SSH tunnel).";
  return node;
}

function problemsOf(d) {
  const out = [];
  (d.failed_units || []).forEach((u) => out.push(["bad", "Service failed: " + u]));
  (d.raid || []).forEach((r) => { if (r.degraded) out.push(["bad", "RAID " + r.name + " is degraded [" + r.health + "]"]); else if (r.progress) out.push(["warn", "RAID " + r.name + ": " + r.progress]); });
  (d.disks || []).forEach((k) => { const p = 100 * k.used / k.total; if (p >= 90) out.push([p >= 95 ? "bad" : "warn", k.mount + " is " + p.toFixed(0) + "% full"]); });
  (d.docker || []).forEach((c) => { if (c.state !== "running" && !/Exited \(0\)/.test(c.status)) out.push(["warn", "Container " + c.name + ": " + c.status]); });
  (d.tunnels || []).forEach((t) => { if (!t.up) out.push(["bad", "VPN tunnel " + t.name + " is down"]); });
  (d.problems || []).forEach((p) => { if (!out.some(([, t]) => p.includes(t))) out.push(["bad", p]); });
  if (d.gpu && d.gpu.reboot_pending) out.push(["warn", "Reboot once to finish the GPU setup (GuC/HuC)"]);
  return out;
}

function renderSlow(d) {
  if (!d.info) return;
  document.querySelectorAll("[data-host]").forEach((n) => { n.textContent = d.info.hostname; n.classList.remove("loading"); });
  $("health").hidden = false;
  $("osline").textContent = d.info.os + ((d.info.ips || []).length ? " · " + d.info.ips.join(", ") : "");
  document.title = d.info.hostname + " · dashboard";
  document.querySelector('.nav a[data-view="media"]').hidden = !d.library;

  // health pill + alerts
  const probs = problemsOf(d), pill = $("health");
  pill.className = "pill" + (probs.some(([k]) => k === "bad") ? " bad" : probs.length ? " warn" : "");
  pill.textContent = probs.length ? probs.length + (probs.length === 1 ? " problem" : " problems") : "All good";
  // the hero (as in the app): the state at a glance
  const hero = $("hero"), bad = probs.some(([k]) => k === "bad");
  hero.className = "hero" + (bad ? " bad" : "");
  $("hero-kicker").textContent = probs.length ? "NEEDS ATTENTION" : "HEALTHY";
  $("hero-title").textContent = pill.textContent;
  $("hero-line").textContent = d.info.os + (live.uptime ? " · up " + uptime(live.uptime) : "");
  const al = $("alerts"); clear(al); al.hidden = !probs.length;
  probs.forEach(([k, t]) => al.append(el("div", "alert " + k, t)));

  // disk tile: the root filesystem (else the fullest)
  const disks = d.disks || [], root = disks.find((k) => k.mount === "/") || disks.slice().sort((a, b) => b.used / b.total - a.used / a.total)[0];
  if (root) {
    const p = 100 * root.used / root.total;
    ring("disk", p);
    $("t-disk-sub").textContent = bytes(root.total - root.used) + " free";
  }

  // this server
  const srv = $("server"); clear(srv); let any = false;
  const fact = (k, v, cls) => { srv.append(el("dt", "", k), el("dd", cls || "", v)); any = true; };
  const codec = { h264: "H.264", hevc: "HEVC", hevc10: "HEVC 10-bit", av1: "AV1", vp9: "VP9" };
  if (live.uptime) fact("Up", uptime(live.uptime));
  if (d.library) {
    const k = d.library.by_kind || {}, parts = [];
    if (k.movie) parts.push(k.movie + " movies");
    if (k.episode) parts.push(k.episode + " episodes");
    if (k.track) parts.push(k.track + " tracks");
    fact("Library", (parts.join(" · ") || "empty") + (d.library.size_bytes ? " · " + bytes(d.library.size_bytes) : ""));
  }
  if (d.gpu) {
    // how busy it is, from the GPU service: the busiest engine, and the video engine (transcoding) when it says
    const g = d.gpu_load, v = g && g.engines && g.engines.video;
    const load = g && g.busy != null ? " · " + Math.round(g.busy) + "% busy" + (v != null ? " (video " + Math.round(v) + "%)" : "") + (g.temp_c != null ? " · " + Math.round(g.temp_c) + "°C" : "") : "";
    fact("GPU", d.gpu.model.replace(/^(Intel|Advanced Micro Devices).*?\[/, "").replace(/\]$/, "") + load + " · encodes " + (d.gpu.encode || []).map((c) => codec[c]).filter(Boolean).join(", "), g && g.busy >= 90 ? "warn" : "");
  }
  (d.tunnels || []).forEach((t) => fact("VPN " + t.name, t.up ? "up" + (t.public_ip ? " · " + t.public_ip : "") + ([t.city, t.country].filter(Boolean).length ? " · " + [t.city, t.country].filter(Boolean).join(", ") : "") : "down · " + t.status, t.up ? "" : "down"));
  if (d.network) (d.network.links || []).forEach((l) => fact("Link " + l.name, l.dev + (l.addr ? " · " + l.addr : "") + " · " + l.state, l.state === "up" ? "" : "down"));
  const running = (d.docker || []).filter((c) => c.state === "running").length;
  if (d.docker) fact("Containers", running + " running" + (d.docker.length > running ? " · " + (d.docker.length - running) + " stopped" : ""));
  $("server-panel").hidden = !any;

  // quick apps on the overview, all apps on Apps
  const web = (d.services || []).filter((s) => s.web && s.port !== (d.access || {}).dashboard_port), other = (d.services || []).filter((s) => !s.web);
  web.sort((a, b) => (/^Port /.test(appName(a)) - /^Port /.test(appName(b))) || appName(a).localeCompare(appName(b)));
  const qa = $("quick-apps"); clear(qa);
  web.slice(0, 12).forEach((s) => {
    const { url, reachable } = appUrl(s), a = el(reachable ? "a" : "span", reachable ? "" : "off");
    if (reachable) { a.href = url; a.target = "_blank"; a.rel = "noopener noreferrer"; }
    a.append(el("span", "dot" + (s.status && s.status >= 500 ? " bad" : "")), document.createTextNode(appName(s)));
    qa.append(a);
  });
  if (!web.length) qa.append(el("p", "muted", "No web apps found yet."));
  if (view === "apps") {
    const sv = $("services"); clear(sv);
    web.forEach((s) => sv.append(serviceCard(s)));
    if (!web.length) sv.append(el("p", "muted", "No web apps found yet."));
    const pr = $("ports"); clear(pr);
    other.forEach((s) => pr.append(el("span", "", ":" + s.port + (s.name ? " " + s.name : "") + " · " + s.owner)));
    const lw = $("links-wrap"), lk = $("links"); clear(lk); lw.hidden = !(d.links || []).length;
    (d.links || []).forEach((l) => { const a = el("a", "card"); a.href = l.url; a.target = "_blank"; a.rel = "noopener noreferrer"; const t = el("div", "title"); t.append(bubble(l.name || l.url), document.createTextNode(l.name || l.url)); a.append(t, el("div", "sub", l.note || l.url)); lk.append(a); });
  }
  if (view !== "system") return;

  // disks, raid, temperatures
  const dk = $("disks"); clear(dk);
  disks.forEach((k) => { const p = 100 * k.used / k.total; dk.append(barRow(k.mount + " · " + k.fs, bytes(k.used) + " / " + bytes(k.total), [{ pct: p, cls: tone(p) }])); });
  if (!disks.length) dk.append(el("p", "muted", "No mounted disks found."));
  const rd = $("raid"); clear(rd);
  (d.raid || []).forEach((r) => rd.append(barRow("RAID " + r.name + " " + r.level, (r.health || r.state) + (r.progress ? " · " + r.progress : ""), [{ pct: 100, cls: r.degraded ? "c-bad" : "c-ok" }])));
  const tp = $("temps"); clear(tp); (d.temps || []).forEach((t) => tp.append(el("span", "", t.label + " " + t.c.toFixed(0) + "°C")));

  // containers
  const dc = $("docker"); clear(dc);
  if (d.docker === null || d.docker === undefined) { dc.append(el("p", "muted", "Docker is not available to the dashboard.")); $("docker-sum").textContent = ""; }
  else {
    $("docker-sum").textContent = running + " of " + d.docker.length + " running";
    const list = el("div", "containers");
    d.docker.forEach((c) => {
      const r = el("div", "ctr");
      r.append(el("span", "dot" + (c.state === "running" ? (/unhealthy/.test(c.status) ? " warn" : "") : " bad")), el("span", "name", c.name), el("span", "state", c.status), el("span", "img", c.image + (c.ports.length ? "  ·  " + c.ports.map((p) => p.host + "→" + p.container).join(" ") : "")));
      list.append(r);
    });
    dc.append(list);
  }
}

// ---------------------------------------------------------------- media: find, library, my list, franchise
let mTab = "find", mStarted = false, mListFilter = "", mSeq = 0;
const ST = { have: ["have it", "have"], pending: ["wanted", "wanted"], added: ["wanted", "wanted"], wanted: ["wanted", "wanted"],
  known: ["known", "known"], unavailable: ["unavailable", "problem"], "not found": ["not found", "problem"], error: ["problem", "problem"] };
const statusChip = (st) => { const [t, c] = ST[st] || [st, ""]; return el("span", "st " + c, t); };
const yearOf = (x) => x.year ? String(x.year) : "";
// release dates ("2027-12-15"): not out yet, and when
const today = () => new Date().toISOString().slice(0, 10);
const isUpcoming = (x) => !!x.released && x.released > today() && x.status !== "have";
const outOn = (r) => {
  const days = Math.round((Date.parse(r) - Date.parse(today())) / 86400000);
  if (days === 1) return "out tomorrow";
  if (days > 1 && days < 14) return "out in " + days + " days";
  return "out " + new Date(r + "T00:00:00").toLocaleDateString(undefined, { day: "numeric", month: "short", year: "numeric" });
};
const KIND = { movie: "Movie", show: "Show", album: "Album", episode: "Episode", track: "Track" };

function toast(text, err) {
  const t = $("toast"); t.textContent = text; t.className = "toast" + (err ? " err" : ""); t.hidden = false;
  clearTimeout(toast.h); toast.h = setTimeout(() => { t.hidden = true; }, 3800);
}
function say(text, err) { const m = $("m-msg"); m.textContent = text || ""; m.className = "msg" + (err ? " err" : ""); }
function loading(text) { const m = $("m-msg"); clear(m); m.className = "msg"; m.append(el("span", "spin"), document.createTextNode(text)); }
function button(text, cls, fn) { const b = el("button", cls, text); b.type = "button"; b.addEventListener("click", fn); return b; }
async function mPost(path, body) {
  const r = await fetch(path, { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
  if (r.status === 401) { location.href = "/login"; throw new Error("signed out"); }
  const d = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(d.error || "Something went wrong.");
  return d;
}
async function act(btn, fn, done, after) {
  const label = btn.textContent; btn.disabled = true; btn.textContent = "…";
  try { const d = await fn(); toast(done(d)); if (after) after(); }
  catch (e) { toast(e.message, true); btn.disabled = false; btn.textContent = label; }
}
function empty(title, text) { const e = el("div", "empty"); e.append(el("strong", "", title)); if (text) e.append(document.createTextNode(text)); return e; }

function posterCard(x, kind) {
  const c = el("div", "pcard"), art = el("div", "art");
  if (x.poster) { const i = el("img"); i.src = x.poster; i.alt = ""; i.loading = "lazy"; i.addEventListener("error", () => { i.remove(); art.prepend(el("div", "ph", x.title)); }); art.append(i); }
  else art.append(el("div", "ph", x.title));
  if (x.status) art.append(statusChip(x.status));
  c.append(art, el("div", "t", (x.artist ? x.artist + " – " : "") + x.title), el("div", "m", [yearOf(x), kind !== "movie" ? KIND[kind] : ""].filter(Boolean).join(" · ") || " "));
  const acts = el("div", "acts");
  if (!x.status || ["known", "unavailable", "not found"].includes(x.status)) {
    acts.append(button("Get it", "primary", (e) => act(e.currentTarget, () => mPost("/api/titles", { query: x.want, kind }), (d) => x.title + ": " + ((d.wanted && d.wanted.note) || "on the list"), () => mRun(true))));
  }
  if (!x.status) acts.append(button("Know", "btn", (e) => act(e.currentTarget, () => mPost("/api/titles", { query: x.want, kind, status: "known" }), () => x.title + ": recorded, not downloaded", () => mRun(true))));
  if (kind === "movie" && x.tmdb) { const b = button("Series", "btn", () => showRelated("tmdb:" + x.tmdb, x.title)); b.title = "Prequels and sequels"; acts.append(b); }
  if (acts.childNodes.length) c.append(acts);
  return c;
}
function thumb(x) {
  if (x.poster) { const i = el("img", "thumb"); i.src = x.poster; i.alt = ""; i.loading = "lazy"; return i; }
  const p = el("div", "thumb ph"); p.append(icon("media")); return p;
}

async function showRelated(q, title) {
  const out = $("m-out"); clear(out); $("m-bar").hidden = true; loading("Looking up the series of " + title + "…");
  try {
    const d = await get("/api/related?" + new URLSearchParams({ q, kind: "movie" }));
    if (d.error) { say(d.error, true); return; }
    say("");
    if (!d.collection) { out.append(empty(title + " is not part of a series")); return; }
    const head = el("div", "section-title"); head.append(el("h2", "", d.collection), button("Back to results", "btn btn-sm", () => mRun()));
    const grid = el("div", "posters"); (d.items || []).forEach((x) => grid.append(posterCard(x, "movie")));
    out.append(head, grid);
  } catch (e) { say("The catalog did not answer.", true); }
}

async function mRun(quiet) {
  const out = $("m-out"), kind = $("m-kind").value, q = $("m-q").value.trim(), seq = ++mSeq;
  if (!quiet) { clear(out); $("m-bar").hidden = true; }
  try {
    if (mTab === "find") {
      if (!q) { say(""); clear(out); out.append(empty("Find something to watch or hear", "Search by title. Results come with posters and what you already have.")); return; }
      if (!quiet) loading("Searching…");
      const d = await get("/api/lookup?" + new URLSearchParams({ q, kind }));
      if (seq !== mSeq) return;
      clear(out);
      if (d.error) { say(d.error, true); return; }
      say("");
      if (!d.length) { out.append(empty("Nothing found", "Try another spelling, or the original title.")); return; }
      const grid = el("div", "posters"); d.forEach((x) => grid.append(posterCard(x, kind))); out.append(grid);
    } else if (mTab === "library") {
      if (!quiet) loading("Searching your library…");
      const d = await get("/api/library?" + new URLSearchParams({ q, kind }));
      if (seq !== mSeq) return;
      clear(out);
      if (d.error) { say(d.error, true); return; }
      say(d.length ? d.length + (d.length === 1 ? " file" : " files") : "");
      if (!d.length) { out.append(empty(q ? "Not in your library" : "Your library is empty", q ? "Look for it under Find." : "")); return; }
      const rows = el("div", "rows");
      d.slice(0, 200).forEach((x) => {
        const what = x.kind === "episode" ? x.show + " · S" + String(x.season || 0).padStart(2, "0") + "E" + String(x.episode || 0).padStart(2, "0") + (x.title ? " · " + x.title : "")
          : x.kind === "track" ? (x.title || "?") : x.title + (x.year ? " (" + x.year + ")" : "");
        const meta = x.kind === "track" ? [(x.artist || "?") + " – " + (x.album || "?")] : [x.height ? x.height + "p" + (x.hdr ? " HDR" : "") : "", x.vcodec ? x.vcodec.toUpperCase() : "", x.alangs ? "audio " + x.alangs : "", (x.slangs || x.ext_subs) ? "subs " + [x.slangs, x.ext_subs].filter(Boolean).join(",") : ""];
        const r = el("div", "row compact"), b = el("div", "body"), end = el("div", "end");
        b.append(el("div", "t", what), el("div", "m", meta.filter(Boolean).join(" · ") || KIND[x.kind]));
        end.append(el("span", "tag", KIND[x.kind] || x.kind));
        r.append(b, end); rows.append(r);
      });
      out.append(rows);
    } else if (mTab === "list") {
      const up = mListFilter === "upcoming";
      let d = await get("/api/titles?" + new URLSearchParams(mListFilter && !up ? { status: mListFilter } : {}));
      if (seq !== mSeq) return;
      if (up && Array.isArray(d)) d = d.filter(isUpcoming).sort((a, b) => a.released.localeCompare(b.released));
      clear(out); say("");
      if (!d.length) { out.append(up ? empty("Nothing upcoming", "Titles on your list that are not out yet show up here, soonest first.") : empty(mListFilter ? "Nothing " + mListFilter : "Your list is empty", "Titles you want, or keep in mind, show up here.")); return; }
      const rows = el("div", "rows");
      d.forEach((x) => {
        const r = el("div", "row"), b = el("div", "body"), end = el("div", "end");
        const note = x.note && !/^in the library$/.test(x.note) ? x.note : "";
        const asked = x.requested_by && !note.includes(x.requested_by) ? "asked by " + x.requested_by : "";
        const meta = [isUpcoming(x) ? outOn(x.released) : yearOf(x), x.kind !== "movie" ? KIND[x.kind] : "", x.collection_name, asked, note].filter(Boolean).join(" · ");
        b.append(el("div", "t", x.title || x.query), el("div", "m", meta));
        end.append(statusChip(x.status));
        if (["known", "unavailable", "not found", "error"].includes(x.status)) end.append(button("Get", "btn btn-sm", (e) => act(e.currentTarget, () => mPost("/api/titles/" + x.id, { status: "wanted" }), () => (x.title || x.query) + ": wanted", () => mRun(true))));
        if (["pending", "added"].includes(x.status)) end.append(button("Don't download", "btn btn-sm", (e) => act(e.currentTarget, () => mPost("/api/titles/" + x.id, { status: "known" }), (d2) => (d2.title && d2.title.note) || "Marked as known", () => mRun(true))));
        end.append(button("Remove", "btn btn-sm", (e) => act(e.currentTarget, () => mPost("/api/titles/" + x.id + "/forget", {}), () => (x.title || x.query) + ": removed", () => mRun(true))));
        r.append(thumb(x), b, end); rows.append(r);
      });
      out.append(rows);
    } else {
      if (!q) { say(""); clear(out); out.append(empty("A whole franchise at once", "Type a name like MCU, Star Wars or Dune: you get every film and show, and pick the ones you want.")); return; }
      await showFranchise(q, "", seq);
    }
  } catch (e) { if (seq === mSeq) say("The catalog did not answer.", true); }
}

async function showFranchise(q, source, seq) {
  seq = seq || ++mSeq;
  const out = $("m-out"), bar = $("m-bar"); clear(out); bar.hidden = true; loading("Looking up " + q + "…");
  const d = await get("/api/franchise?" + new URLSearchParams(source ? { q, source } : { q }));
  if (seq !== mSeq) return;   // a newer search is under way
  clear(out);
  if (d.error) { say(d.error, true); return; }
  say("");
  const items = d.items || [], have = items.filter((x) => x.status === "have").length;
  const head = el("div", "section-title"); head.append(el("h2", "", d.name), el("span", "muted", items.length + " titles · you have " + have));
  out.append(head);
  if ((d.alternatives || []).length) {
    const alts = el("div", "alts"); alts.append(el("span", "", "Not the one?"));
    d.alternatives.slice(0, 5).forEach((a) => alts.append(button(a.name, "chip", () => showFranchise(q, a.source))));
    out.append(alts);
  }
  const rows = el("div", "rows"), boxes = [];
  const update = () => {
    const n = boxes.filter(([cb]) => cb.checked).length, missing = boxes.filter(([cb, x]) => !cb.disabled && !x.status).length;
    clear(bar); bar.hidden = false;
    bar.append(el("span", "count", n ? n + " selected" : missing + " you don't have"));
    const right = el("div", "toolbar");
    if (missing) right.append(button(n ? "Clear" : "Select missing", "btn btn-sm", () => { boxes.forEach(([cb, x]) => { if (!cb.disabled) cb.checked = !n && !x.status; }); update(); }));
    const go = button(n ? "Get " + n : "Get selected", "primary btn-sm", (e) => {
      const pick = boxes.filter(([cb]) => cb.checked).map(([, x]) => ({ kind: x.kind, tmdb: x.tmdb, title: x.title, year: x.year }));
      act(e.currentTarget, () => mPost("/api/franchise", { items: pick }), (r) => (r.wanted || []).length + " title(s) on your list", () => showFranchise(q, d.source));
    });
    go.disabled = !n; right.append(go); bar.append(right);
  };
  items.forEach((x) => {
    const locked = ["have", "wanted"].includes(x.status), r = el("label", "row compact" + (locked ? " locked" : ""));
    const cb = el("input"); cb.type = "checkbox"; cb.disabled = locked; cb.setAttribute("aria-label", x.title);
    cb.addEventListener("change", update); boxes.push([cb, x]);
    const b = el("div", "body"); b.append(el("div", "t", x.title), el("div", "m", [yearOf(x), x.kind === "show" ? "Show" : ""].filter(Boolean).join(" · ")));
    const end = el("div", "end"); if (x.status) end.append(statusChip(x.status));
    r.append(cb, thumb(x), b, end); rows.append(r);
  });
  out.append(rows);
  update();
}

const PLACEHOLDER = { library: "Search your library", franchise: "A franchise: MCU, Star Wars, Dune…" };
const kindWord = () => ({ movie: "movies", show: "shows", album: "albums" }[$("m-kind").value]);
function setTab(t) {
  mTab = t; mSeq++;
  document.querySelectorAll("#v-media [data-tab]").forEach((b) => b.setAttribute("aria-selected", String(b.dataset.tab === t)));
  const list = t === "list";
  $("m-form").hidden = list; $("m-chips").hidden = !list;
  $("m-kind").hidden = t === "franchise";
  $("m-q").placeholder = t === "find" ? "Search " + kindWord() : PLACEHOLDER[t];
  $("m-bar").hidden = true; say("");
  if (list) renderChips();
  mRun();
}
// a watchlist from elsewhere onto the list (IMDb/Letterboxd CSV, Trakt JSON, one title per line)
function importPanel() {
  const p = el("div", "panel import"), ta = el("textarea"), file = el("input"), st = el("select"), go = el("button", "primary", "Import"), res = el("div", "m");
  ta.rows = 6; ta.placeholder = "Paste a list: one title per line, like Heat (1995), or an IMDb/Letterboxd CSV export";
  file.type = "file"; file.accept = ".csv,.json,.txt,text/plain,text/csv,application/json";
  file.addEventListener("change", async () => { const f = file.files[0]; if (!f) return; if (f.size > 2 << 20) { toast("That file is larger than 2 MB", true); return; } ta.value = await f.text(); });
  [["wanted", "Get them (download)"], ["known", "Just record them"]].forEach(([v, t]) => { const o = el("option", "", t); o.value = v; st.append(o); });
  go.type = "button";
  go.addEventListener("click", () => {
    if (!ta.value.trim()) return;
    if (st.value === "wanted" && !confirm("Get everything on this list? Each title is downloaded to the server.")) return;
    act(go, () => mPost("/api/import", { text: ta.value, status: st.value }), (d) => {
      clear(res);
      res.append(el("strong", "", d.listed + " added"), document.createTextNode([d.already ? " · " + d.already + " already on the list" : "", d.failed && d.failed.length ? " · " + d.failed.length + " not added" : ""].join("")));
      (d.failed || []).forEach((f) => res.append(el("div", "bad", f)));
      go.disabled = false; go.textContent = "Import";
      return d.listed + " titles added";
    });
  });
  const row = el("div", "toolbar"); row.append(file, st, go);
  p.append(el("h2", "", "Import a list"), ta, row, res);
  return p;
}
function renderChips() {
  const c = $("m-chips"); clear(c);
  [["", "Everything"], ["upcoming", "Upcoming"], ["wanted", "Wanted"], ["known", "Known"], ["unavailable", "Unavailable"], ["have", "Have it"], ["not found", "Not found"]].forEach(([v, label]) => {
    const b = button(label, "chip", () => { mListFilter = v; renderChips(); mRun(); }); b.setAttribute("aria-pressed", String(mListFilter === v)); c.append(b);
  });
  const imp = button("Import a list…", "chip", () => {
    const out = $("m-out"), have = out.querySelector(".import");
    if (have) { have.remove(); return; }
    out.prepend(importPanel());
  });
  c.append(imp);
}
document.querySelectorAll("#v-media [data-tab]").forEach((b) => b.addEventListener("click", () => setTab(b.dataset.tab)));
$("m-kind").addEventListener("change", () => { if (mTab === "find") $("m-q").placeholder = "Search " + kindWord(); if ($("m-q").value.trim()) mRun(); });
$("m-form").addEventListener("submit", (e) => { e.preventDefault(); $("m-q").blur(); mRun(); });

// ---------------------------------------------------------------- polling
async function get(path) {
  const r = await fetch(path, { credentials: "same-origin", cache: "no-store" });
  if (r.status === 401) { location.href = "/login"; throw new Error("signed out"); }
  return r.json();
}
// a background tab does not poll (the server also slows its sampling down when nobody is looking)
async function tickLive() { if (document.hidden) return; try { live = await get("/api/live"); renderLive(live); } catch (e) { /* retry next tick */ } }
async function tickSlow() {
  if (document.hidden) return;
  try { slow = await get("/api/slow"); } catch (e) { return; }
  renderSlow(slow);
  if (view === "media" && !slow.library) show("overview");
}
document.addEventListener("visibilitychange", () => { if (!document.hidden) { tickLive(); tickSlow(); } });
let resizeT; window.addEventListener("resize", () => { clearTimeout(resizeT); resizeT = setTimeout(() => { if (live.cpu) renderLive(live); }, 150); });
window.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => { if (live.cpu) renderLive(live); });

$("sort-cpu").addEventListener("click", () => { sortBy = "cpu"; $("sort-cpu").setAttribute("aria-pressed", "true"); $("sort-mem").setAttribute("aria-pressed", "false"); renderProcs(live); });
$("sort-mem").addEventListener("click", () => { sortBy = "mem"; $("sort-mem").setAttribute("aria-pressed", "true"); $("sort-cpu").setAttribute("aria-pressed", "false"); renderProcs(live); });
$("pfilter").addEventListener("input", (e) => { filter = e.target.value.toLowerCase(); renderProcs(live); });
$("copy-tunnel").addEventListener("click", async () => {
  const cmd = tunnelCmd();
  try { await navigator.clipboard.writeText(cmd); toast("Copied. Run it on your computer, then open the apps on 127.0.0.1"); } catch (e) { window.prompt("Copy this command:", cmd); }
});

let start = location.hash.slice(1);
if (!VIEWS.includes(start)) { try { start = localStorage.getItem("sf-view") || "overview"; } catch (e) { start = "overview"; } }
show(start);
tickLive(); tickSlow();
setInterval(tickLive, 1500);
setInterval(tickSlow, 10000);

// installable on a phone: the worker only shows an offline page when the server does not answer (see sw.js)
if ("serviceWorker" in navigator && window.isSecureContext) navigator.serviceWorker.register("/sw.js").catch(() => {});
