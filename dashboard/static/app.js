"use strict";
// All dynamic content is inserted with textContent / DOM APIs only (never innerHTML).
const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text !== undefined) e.textContent = text; return e; };
const clear = (n) => { while (n.firstChild) n.removeChild(n.firstChild); };

const KB = 1024;
function bytes(n) { if (!isFinite(n)) return "–"; const u = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]; let i = 0; while (n >= KB && i < u.length - 1) { n /= KB; i++; } return (n >= 100 || i === 0 ? n.toFixed(0) : n.toFixed(1)) + " " + u[i]; }
const rate = (n) => bytes(n) + "/s";
function uptime(s) { const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60); return (d ? d + "d " : "") + (d || h ? h + "h " : "") + m + "m"; }
const tone = (p) => p >= 90 ? "c-bad" : p >= 70 ? "c-warn" : "c-ok";

let sortBy = "cpu", filter = "", slow = {}, live = {};

// ---------------------------------------------------------------- graphs
function spark(canvas, series, opts) {
  const ctx = canvas.getContext("2d"), W = canvas.width, H = canvas.height;
  ctx.clearRect(0, 0, W, H);
  ctx.strokeStyle = "#232b37"; ctx.lineWidth = 1;
  for (let i = 1; i < 4; i++) { const y = Math.round(H * i / 4) + .5; ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(W, y); ctx.stroke(); }
  const max = opts.max || Math.max(1, ...series.flatMap((s) => s.data)) * 1.15;
  series.forEach((s) => {
    const d = s.data; if (d.length < 2) return;
    const step = W / (Math.max(d.length, 120) - 1);
    ctx.beginPath();
    d.forEach((v, i) => { const x = W - (d.length - 1 - i) * step, y = H - Math.min(v / max, 1) * (H - 4) - 2; i ? ctx.lineTo(x, y) : ctx.moveTo(x, y); });
    ctx.strokeStyle = s.color; ctx.lineWidth = 2; ctx.stroke();
    ctx.lineTo(W, H); ctx.lineTo(W - (d.length - 1) * step, H); ctx.closePath();
    ctx.fillStyle = s.color + "22"; ctx.fill();
  });
  ctx.fillStyle = "#8793a3"; ctx.font = "11px ui-monospace,monospace";
  ctx.fillText(opts.label ? opts.label(max) : "", 6, 12);
}

function barRow(label, right, segs) {
  const row = el("div", "bar-row"), top = el("div", "bar-label");
  top.append(el("span", "", label), el("span", "muted", right));
  const bar = el("div", "bar");
  segs.forEach((s) => { const i = el("i", s.cls); i.style.width = Math.max(0, Math.min(100, s.pct)) + "%"; bar.append(i); });
  row.append(top, bar); return row;
}

// ---------------------------------------------------------------- live panel
function renderLive(d) {
  if (!d.cpu) return;
  $("cpu-sum").textContent = d.cpu.total.toFixed(0) + "% · " + d.ncpu + " cores";
  spark($("cpu-graph"), [{ data: d.history.cpu, color: "#5eead4" }, { data: d.history.mem, color: "#a78bfa" }], { max: 100, label: () => "cpu (green) · memory (violet)  0–100%" });
  const cores = $("cores"); clear(cores);
  d.cpu.cores.forEach((p, i) => {
    const r = el("div"), l = el("div", "bar-label"); l.append(el("span", "", "cpu" + i), el("span", "muted", p.toFixed(0) + "%"));
    const b = el("div", "bar"), f = el("i", tone(p)); f.style.width = p + "%"; b.append(f); r.append(l, b); cores.append(r);
  });
  $("loadline").textContent = "load " + d.load.map((x) => x.toFixed(2)).join("  ") + " · " + d.nprocs + " processes";
  $("clock").textContent = "up " + uptime(d.uptime) + " · " + new Date().toLocaleTimeString();

  const m = d.mem, pct = (x) => m.total ? 100 * x / m.total : 0;
  const mb = $("mem-bars"); clear(mb);
  mb.append(barRow("RAM", bytes(m.used) + " / " + bytes(m.total), [{ pct: pct(m.used), cls: tone(pct(m.used)) }, { pct: pct(m.cached), cls: "c-mute" }]));
  if (m.swap_total) mb.append(barRow("Swap", bytes(m.swap_used) + " / " + bytes(m.swap_total), [{ pct: 100 * m.swap_used / m.swap_total, cls: "c-blue" }]));
  $("mem-sum").textContent = pct(m.used).toFixed(0) + "% used · " + bytes(m.available) + " available";

  $("net-sum").textContent = "↓ " + rate(d.net.rx) + "  ↑ " + rate(d.net.tx);
  spark($("net-graph"), [{ data: d.history.rx, color: "#60a5fa" }, { data: d.history.tx, color: "#fbbf24" }], { label: (mx) => "down (blue) · up (yellow)  peak " + rate(mx) });
  $("io-sum").textContent = "read " + rate(d.diskio.read) + "  write " + rate(d.diskio.write);
  spark($("io-graph"), [{ data: d.history.dr, color: "#4ade80" }, { data: d.history.dw, color: "#f87171" }], { label: (mx) => "read (green) · write (red)  peak " + rate(mx) });
  renderProcs(d);
}

function renderProcs(d) {
  const rows = (d.procs || []).filter((p) => !filter || (p.name + " " + p.user + " " + p.cmd + " " + p.pid).toLowerCase().includes(filter));
  rows.sort((a, b) => sortBy === "cpu" ? b.cpu - a.cpu : b.rss - a.rss);
  const body = $("ptable").tBodies[0]; clear(body);
  rows.slice(0, 25).forEach((p) => {
    const tr = el("tr");
    [[p.pid, ""], [p.name, ""], [p.user, ""], [p.cpu.toFixed(1), "num"], [bytes(p.rss), "num"], [p.cmd, "muted"]].forEach(([t, c]) => tr.append(el("td", c, String(t))));
    body.append(tr);
  });
  $("pcount").textContent = "Top " + Math.min(25, rows.length) + " of " + d.nprocs + " processes (CPU % is per core, like top)";
}

// ---------------------------------------------------------------- slow panel
const host = location.hostname, viaLocal = ["127.0.0.1", "localhost", "[::1]"].includes(host);
// opened through a proxy (HTTPS on the default port, by name: a domain, a Cloudflare link): that name only
// leads to the dashboard, so the other apps' links use the server's own address (they work at home)
const viaProxy = !viaLocal && location.protocol === "https:" && !location.port && !/^\d+\.\d+\.\d+\.\d+$/.test(host);
const isPrivate = (ip) => /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(ip);

function tunnelCmd() {
  const a = slow.access || {}; const loop = (slow.services || []).filter((s) => s.scope === "loopback" && s.web).map((s) => s.port);
  if (a.dashboard_port && !loop.includes(a.dashboard_port)) loop.push(a.dashboard_port);
  const target = (viaLocal ? (a.public_host || "<server-ip>") : host);
  return "ssh -N " + loop.map((p) => "-L " + p + ":127.0.0.1:" + p).join(" ") + " -p " + (a.ssh_port || 22) + " " + (a.ssh_user || "admin") + "@" + target;
}

function serviceCard(s) {
  const reachable = s.scope !== "loopback" || viaLocal;
  // a service bound to one specific IPv4 address is only reachable on that address
  const home = ((slow.info || {}).ips || []).find(isPrivate) || ((slow.info || {}).ips || [])[0] || host;
  const where = s.scope === "loopback" ? "127.0.0.1" : (s.scope === "addr" && /^\d+\.\d+\.\d+\.\d+$/.test(s.addr) ? s.addr : (viaProxy ? home : host));
  const url = "http://" + where + ":" + s.port + "/";
  const node = reachable ? el("a", "card") : el("div", "card off");
  if (reachable) { node.href = url; node.target = "_blank"; node.rel = "noopener noreferrer"; }
  const t = el("div", "title"); const dot = el("span", "dot" + (s.status && s.status >= 500 ? " bad" : "")); t.append(dot, document.createTextNode(s.name || s.title || ("Port " + s.port)));
  const sub = el("div", "sub");
  sub.append(el("span", "", ":" + s.port));
  sub.append(el("span", "badge " + (s.scope === "loopback" ? "local" : "lan"), s.scope === "loopback" ? "localhost only" : "network"));
  if (s.status) sub.append(el("span", "", "HTTP " + s.status));
  if (reachable && viaProxy && s.scope !== "loopback") sub.append(el("span", "badge local", "at home"));
  node.append(t, sub);
  if (!reachable) node.title = "Listens on localhost only. Use the SSH tunnel button, then open this page via 127.0.0.1.";
  else if (viaProxy && s.scope !== "loopback") node.title = "You opened the dashboard through " + host + ", which only leads to the dashboard. This app answers at " + where + ":" + s.port + " on your home network (or through a VPN / the SSH tunnel).";
  return node;
}

function renderSlow(d) {
  if (!d.info) return;
  $("host").textContent = d.info.hostname;
  $("osline").textContent = d.info.os + " · kernel " + d.info.kernel + ((d.info.ips || []).length ? " · " + d.info.ips.join(", ") : "");
  document.title = d.info.hostname + " · dashboard";

  const web = (d.services || []).filter((s) => s.web), other = (d.services || []).filter((s) => !s.web);
  const sv = $("services"); clear(sv);
  web.forEach((s) => sv.append(serviceCard(s)));
  if (!web.length) sv.append(el("div", "muted", "No web services detected yet."));
  const pr = $("ports"); clear(pr);
  other.forEach((s) => pr.append(el("span", "", ":" + s.port + (s.name ? " " + s.name : "") + " · " + (s.scope === "loopback" ? "local" : "network") + " · " + s.owner)));
  const lw = $("links-wrap"), lk = $("links"); clear(lk); lw.hidden = !(d.links || []).length;
  (d.links || []).forEach((l) => { const a = el("a", "card"); a.href = l.url; a.target = "_blank"; a.rel = "noopener noreferrer"; a.append(el("div", "title", l.name || l.url), el("div", "sub", l.note || l.url)); lk.append(a); });

  // alerts
  const al = $("alerts"); clear(al); const alerts = [];
  (d.failed_units || []).forEach((u) => alerts.push(["bad", "Failed service: " + u]));
  (d.raid || []).forEach((r) => { if (r.degraded) alerts.push(["bad", "RAID " + r.name + " is DEGRADED [" + r.health + "]"]); else if (r.progress) alerts.push(["warn", "RAID " + r.name + ": " + r.progress]); });
  (d.disks || []).forEach((k) => { const p = 100 * k.used / k.total; if (p >= 90) alerts.push([p >= 95 ? "bad" : "warn", k.mount + " is " + p.toFixed(0) + "% full"]); });
  (d.docker || []).forEach((c) => { if (c.state !== "running" && !/Exited \(0\)/.test(c.status)) alerts.push(["warn", "Container " + c.name + ": " + c.status]); });
  (d.problems || []).forEach((p) => { if (!alerts.some(([, t]) => p.includes(t))) alerts.push(["bad", p]); });
  if (d.gpu && d.gpu.reboot_pending) alerts.push(["warn", "Reboot once to finish the GPU setup (GuC/HuC)"]);
  al.hidden = !alerts.length; alerts.forEach(([k, t]) => al.append(el("div", "alert " + k, t)));

  // this server: GPU, connections, library
  const srv = $("server"); clear(srv); let any = false;
  const kv = (k, v) => { const r = el("div", "kv"); r.append(el("span", "muted", k), el("span", "", v)); srv.append(r); any = true; };
  const codec = { h264: "H.264", hevc: "HEVC", hevc10: "HEVC 10-bit", av1: "AV1", vp9: "VP9" };
  if (d.gpu) kv("GPU", d.gpu.model + " · " + String(d.gpu.method || "").toUpperCase() + " encodes " + (d.gpu.encode || []).map((c) => codec[c]).filter(Boolean).join(", "));
  if (d.network) {
    (d.network.links || []).forEach((l) => kv("Link " + l.name, l.dev + " · " + (l.state === "up" ? "up" : l.state) + (l.addr ? " · " + l.addr : "")));
    (d.network.exposed || []).forEach((x) => kv(x.app, "port " + x.port + " on " + x.links.join(", ")));
  }
  (d.tunnels || []).forEach((t) => kv("VPN " + t.name, t.up
    ? "up" + (t.public_ip ? " · exits at " + t.public_ip : "") + ([t.city, t.country].filter(Boolean).length ? " (" + [t.city, t.country].filter(Boolean).join(", ") + ")" : "")
    : "DOWN · " + t.status));
  if (d.library) {
    const k = d.library.by_kind || {};
    kv("Library", (k.movie || 0) + " movies · " + (k.episode || 0) + " episodes of " + (d.library.shows || 0) + " shows · " + (k.track || 0) + " tracks");
    kv("", bytes(d.library.size_bytes || 0) + " · " + (d.library.hours || 0) + " hours" + (d.library.hdr ? " · " + d.library.hdr + " HDR" : ""));
  }
  $("server-panel").hidden = !any;

  // disks
  const dk = $("disks"); clear(dk);
  (d.disks || []).forEach((k) => { const p = 100 * k.used / k.total; dk.append(barRow(k.mount + "  (" + k.fs + ", " + k.device + ")", bytes(k.used) + " / " + bytes(k.total) + " · " + p.toFixed(0) + "%", [{ pct: p, cls: tone(p) }])); });
  if (!(d.disks || []).length) dk.append(el("div", "muted", "No mounted disks found."));
  const rd = $("raid"); clear(rd);
  (d.raid || []).forEach((r) => { const ok = !r.degraded; const row = el("div", "bar-row"); row.append(el("div", "bar-label", "")); row.firstChild.append(el("span", "", "RAID " + r.name + " " + r.level), el("span", ok ? "muted" : "", (r.health || r.state) + (r.progress ? " · " + r.progress : ""))); const b = el("div", "bar"), f = el("i", ok ? "c-ok" : "c-bad"); f.style.width = "100%"; b.append(f); row.append(b); rd.append(row); });
  const tp = $("temps"); clear(tp); (d.temps || []).forEach((t) => tp.append(el("span", "", t.label + " " + t.c.toFixed(0) + "°C")));

  // docker
  const dc = $("docker"); clear(dc);
  if (d.docker === null || d.docker === undefined) { dc.append(el("div", "muted", "Docker not available to the dashboard.")); $("docker-sum").textContent = ""; }
  else {
    const running = d.docker.filter((c) => c.state === "running").length; $("docker-sum").textContent = running + " running / " + d.docker.length;
    const tw = el("div", "table-wrap"), t = el("table"), hd = el("thead"), hr = el("tr");
    ["Container", "State", "Ports", "Image"].forEach((h) => hr.append(el("th", "", h))); hd.append(hr); t.append(hd);
    const tb = el("tbody");
    d.docker.forEach((c) => { const tr = el("tr"); const st = el("td"); st.append(el("span", "dot" + (c.state === "running" ? "" : " bad")), document.createTextNode(c.status)); tr.append(el("td", "", c.name), st, el("td", "muted", c.ports.map((p) => p.host + "→" + p.container).join(" ")), el("td", "muted", c.image)); tb.append(tr); });
    t.append(tb); tw.append(t); dc.append(tw);
  }
}

// ---------------------------------------------------------------- media: find, library, list, franchise (medialib)
let mTab = "find";
const mStatus = { have: ["have it", "have"], wanted: ["wanted", "added"], pending: ["wanted", "added"], added: ["wanted", "added"],
  known: ["known", "nf"], unavailable: ["unavailable", "error"], "not found": ["not found", "error"], error: ["problem", "error"] };
function badge(st) { const [t, c] = mStatus[st] || [st || "", ""]; return st ? el("span", "st " + c, t) : el("span"); }
function yr(x) { return x.year ? " (" + x.year + ")" : ""; }
function btn(text, fn, ghost = true) { const b = el("button", ghost ? "ghost" : "", text); b.type = "button"; b.addEventListener("click", fn); return b; }
async function mPost(path, body) {
  const r = await fetch(path, { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
  if (r.status === 401) { location.href = "/login"; throw new Error("signed out"); }
  const d = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(d.error || "Something went wrong.");
  return d;
}
function say(t) { $("m-msg").textContent = t || ""; }
async function act(fn, done) { try { say("…"); const d = await fn(); say(done(d)); } catch (e) { say(e.message); } }

function card(x, kind) {
  const r = el("div", "mrow");
  if (x.poster) { const i = el("img", "poster"); i.src = x.poster; i.alt = ""; i.loading = "lazy"; r.append(i); } else r.append(el("div", "poster none"));
  const body = el("div", "mbody");
  const head = el("div", "mhead"); head.append(el("strong", "", (x.artist ? x.artist + " - " : "") + x.title + yr(x)), badge(x.status));
  body.append(head);
  if (x.overview) body.append(el("div", "note", x.overview));
  const acts = el("div", "actions");
  if (!x.status || ["known", "unavailable", "not found"].includes(x.status)) {
    acts.append(btn("Get it", () => act(() => mPost("/api/titles", { query: x.want, kind }), (d) => (d.wanted && d.wanted.note) || "On the list."), false));
  }
  if (!x.status) acts.append(btn("Know it", () => act(() => mPost("/api/titles", { query: x.want, kind, status: "known" }), () => "Recorded, not downloaded.")));
  if (kind === "movie" && x.tmdb) acts.append(btn("Series", () => showRelated("tmdb:" + x.tmdb)));
  body.append(acts); r.append(body);
  return r;
}
async function showRelated(q) {
  const out = $("m-out"); clear(out); say("Looking up the series…");
  try {
    const d = await get("/api/related?" + new URLSearchParams({ q, kind: "movie" }));
    if (d.error) { say(d.error); return; }
    if (!d.collection) { say("Not part of a series."); return; }
    say(""); out.append(el("h3", "", d.collection));
    (d.items || []).forEach((x) => out.append(card(x, "movie")));
  } catch (e) { say("The catalog did not answer."); }
}
async function mRun() {
  const out = $("m-out"), kind = $("m-kind").value, q = $("m-q").value.trim();
  clear(out); say("…");
  try {
    if (mTab === "find") {
      const d = await get("/api/lookup?" + new URLSearchParams({ q, kind }));
      if (d.error) { say(d.error); return; }
      say(d.length ? "" : "Nothing found."); d.forEach((x) => out.append(card(x, kind)));
    } else if (mTab === "library") {
      const d = await get("/api/library?" + new URLSearchParams({ q, kind }));
      if (d.error) { say(d.error); return; }
      say(d.length ? d.length + " file(s)" : "Not in the library.");
      d.slice(0, 200).forEach((x) => {
        const r = el("div", "wrow"), what = x.kind === "episode" ? x.show + " S" + String(x.season || 0).padStart(2, "0") + "E" + String(x.episode || 0).padStart(2, "0") + " " + (x.title || "")
          : x.kind === "track" ? (x.artist || "?") + " - " + (x.album || "?") + " - " + (x.title || "") : x.title + yr(x);
        r.append(el("span", "st have", x.height ? x.height + "p" : x.kind), el("span", "", what), el("span", "note", [x.alangs && "audio " + x.alangs, (x.slangs || x.ext_subs) && "subs " + [x.slangs, x.ext_subs].filter(Boolean).join(",")].filter(Boolean).join(" · ")));
        out.append(r);
      });
    } else if (mTab === "list") {
      const d = await get("/api/titles?" + new URLSearchParams({ status: $("m-status").value }));
      say(d.length ? "" : "Nothing here yet.");
      d.forEach((x) => {
        const r = el("div", "wrow"), acts = el("span", "actions");
        if (["known", "unavailable", "not found", "error"].includes(x.status)) acts.append(btn("Get", () => act(() => mPost("/api/titles/" + x.id, { status: "wanted" }), () => "Wanted.").then(mRun)));
        if (["pending", "added"].includes(x.status)) acts.append(btn("Known", () => act(() => mPost("/api/titles/" + x.id, { status: "known" }), (d2) => (d2.title && d2.title.note) || "Known.").then(mRun)));
        acts.append(btn("Forget", () => act(() => mPost("/api/titles/" + x.id + "/forget", {}), () => "Forgotten.").then(mRun)));
        r.append(badge(x.status), el("span", "", (x.title || x.query) + yr(x) + (x.kind !== "movie" ? "  " + x.kind : "")),
          el("span", "note", [x.collection_name, x.requested_by && "asked by " + x.requested_by, x.note].filter(Boolean).join(" · ")), acts);
        out.append(r);
      });
    } else {
      await showFranchise(q, "");
    }
  } catch (e) { say("The catalog did not answer."); }
}
async function showFranchise(q, source) {
  const out = $("m-out"); clear(out); say("Looking it up…");
  const d = await get("/api/franchise?" + new URLSearchParams(source ? { q, source } : { q }));
  if (d.error) { say(d.error); return; }
  say(""); out.append(el("h3", "", d.name + " · " + (d.items || []).length + " titles"));
  if ((d.alternatives || []).length) {
    const alt = el("div", "note"); alt.append("Not this one? ");
    d.alternatives.slice(0, 5).forEach((a) => { const b = btn(a.name, () => showFranchise(q, a.source)); alt.append(b, " "); });
    out.append(alt);
  }
  const boxes = [];
  (d.items || []).forEach((x) => {
    const r = el("label", "wrow"), cb = el("input"); cb.type = "checkbox"; cb.disabled = ["have", "wanted"].includes(x.status);
    boxes.push([cb, x]);
    r.append(cb, badge(x.status), el("span", "", x.title + yr(x) + (x.kind === "show" ? "  show" : "")));
    out.append(r);
  });
  const go = btn("Get selected", () => {
    const items = boxes.filter(([cb]) => cb.checked).map(([, x]) => ({ kind: x.kind, tmdb: x.tmdb, title: x.title, year: x.year }));
    if (!items.length) { say("Tick the ones you want."); return; }
    act(() => mPost("/api/franchise", { items }), (r) => (r.wanted || []).length + " title(s) on the wanted list.").then(() => showFranchise(q, d.source));
  }, false);
  const all = btn("Tick everything missing", () => boxes.forEach(([cb, x]) => { if (!cb.disabled && !x.status) cb.checked = true; }));
  const bar = el("div", "actions"); bar.append(go, all); out.append(bar);
}
document.querySelectorAll("#media-panel [data-tab]").forEach((b) => b.addEventListener("click", () => {
  mTab = b.dataset.tab;
  document.querySelectorAll("#media-panel [data-tab]").forEach((x) => x.classList.toggle("on", x === b));
  const list = mTab === "list";
  $("m-q").hidden = list; $("m-q").required = !list; $("m-status").hidden = !list;
  $("m-kind").hidden = list || mTab === "franchise"; $("m-year").hidden = true; $("m-artist").hidden = true;
  $("m-q").placeholder = { find: "A title", library: "Search your library", franchise: "A franchise: MCU, Star Wars, Dune…" }[mTab] || "";
  $("m-go").textContent = list ? "Show" : "Search";
  clear($("m-out")); say("");
  if (list) mRun();
}));
$("m-form").addEventListener("submit", (e) => { e.preventDefault(); mRun(); });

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
  try { slow = await get("/api/slow"); renderSlow(slow); } catch (e) { return; /* retry next tick */ }
  // the media catalog: shown where there is one
  $("media-panel").hidden = !slow.library;
}
document.addEventListener("visibilitychange", () => { if (!document.hidden) { tickLive(); tickSlow(); } });

$("sort-cpu").addEventListener("click", () => { sortBy = "cpu"; $("sort-cpu").classList.add("on"); $("sort-mem").classList.remove("on"); renderProcs(live); });
$("sort-mem").addEventListener("click", () => { sortBy = "mem"; $("sort-mem").classList.add("on"); $("sort-cpu").classList.remove("on"); renderProcs(live); });
$("pfilter").addEventListener("input", (e) => { filter = e.target.value.toLowerCase(); renderProcs(live); });
$("copy-tunnel").addEventListener("click", async () => {
  const b = $("copy-tunnel"), cmd = tunnelCmd();
  try { await navigator.clipboard.writeText(cmd); b.textContent = "Copied ✓"; } catch (e) { window.prompt("Copy this command:", cmd); }
  setTimeout(() => { b.textContent = "Copy SSH tunnel command"; }, 2000);
});

tickLive(); tickSlow();
setInterval(tickLive, 1500);
setInterval(tickSlow, 10000);
