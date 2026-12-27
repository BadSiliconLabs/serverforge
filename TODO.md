# TODO

Everything we want to add, grouped by area. The **working order** below is the order I am doing
them in; done items are ticked here and described in CHANGELOG.md.

## Working order

1. Project basics: LICENSE, CONTRIBUTING, SECURITY.md, issue templates
2. Intel integrated graphics (Iris Xe / Arc): hardware transcoding done right
3. Notifications: mail relay + alerts (backups, RAID, SMART, failed units, tunnels)
4. Media library database (independent of Jellyfin/Navidrome, auto-updated)
5. Navidrome
6. The connection manager (named links, per-app ingress, multi-uplink return routing)
7. Local DNS + ad blocking, HTTPS inside the LAN, single sign-on
8. Media extras (disk-space guard, schedules, Bazarr, Recyclarr, Unpackerr, ...)
9. Storage and power (mergerfs + SnapRAID, snapshots, UPS, spindown, NVIDIA)
10. Operations (status, drift, module removal, restore tests, multi-server, encrypted config)
11. More apps, agents (MCP), Anvil extras, platforms and testing, upkeep
12. Release 1.5.0 (then a release after each larger batch)

## Release

- [x] Release 1.5.0: agent support (`--json`, AGENTS.md, skill), Jellyfin on the LAN, VPN tunnels per
      app, the medialink fixes, and what is done from this list by then.
- [ ] Decide the CI trigger policy (today: every push and PR). Options: PRs + tags + manual only.

## Project basics

- [x] LICENSE: AGPL-3.0-or-later with an attribution term (section 7(b), in NOTICE).
- [x] CONTRIBUTING.md, SECURITY.md (how to report a vulnerability), issue and PR templates.
- [x] Signed releases with checksums, and a one-line installer that verifies them.
- [x] Split the two largest files (medialink: lib/medialink/*.sh; the dashboard: common, sysinfo, dockerinfo).
- [ ] Translations of the wizard and the manual steps (Italian first).

## Hardware: GPUs

- [x] **Intel integrated graphics (Iris Xe, UHD, Arc iGPU)**: detect the GPU and its generation,
      install the right VA-API driver (iHD / intel-media-va-driver-non-free, firmware), enable GuC/HuC
      where it helps (low-power encoding), give the containers the `render` group, switch on Intel
      QuickSync in Jellyfin through its API (with the codecs the GPU can decode and encode), use it
      in Tunarr/ErsatzTV and Immich, check it with `vainfo`, and show the GPU and its load
      (`intel_gpu_top`) in the anvil screen and the dashboard.
- [x] The GPU in the dashboard.
- [x] GPU load in the dashboard (`serverforge-dash-gpu`: intel_gpu_top, amdgpu sysfs, nvidia-smi) and in anvil.
- [x] NVIDIA GPUs (driver + container toolkit) for Jellyfin transcoding.
- [x] NVIDIA for Immich: NVENC for video, machine learning on the card (the CUDA image).
- [x] AMD GPUs (Mesa VA-API) checked the same way.

## Notifications and monitoring

- [x] A mail relay (msmtp) so cron, unattended-upgrades and smartd mail reaches you.
- [x] Alerts through ntfy / e-mail / Telegram: failed backups, degraded RAID, SMART warnings, failed
      units, a VPN tunnel down, disk nearly full, fail2ban bans (digest).
- [x] An uptime/health page for the services (or Uptime Kuma): `APPS="uptime"`.
- [ ] Log shipping option (Loki / journal-remote) for several servers.

## Networking: the connection manager

- [x] Named host connections: `NET_LINKS="lan=wlan0 wan=eth0"`, used instead of interface names or
      addresses (DHCP can change them).
- [x] Per-app ingress: `EXPOSE_jellyfin="lan wan"`, enforced per interface in the DOCKER-USER chain
      (Docker bypasses ufw), so it survives address changes.
- [x] Multi-uplink return routing: replies leave through the connection the request came in on
      (connmark + `ip rule fwmark` + a routing table per link).
- [x] Per-app egress through a host connection (`MEDIA_ROUTES="sonarr=link:wan"`), next to `app=<tunnel>`.
- [x] A `connections` view: links, addresses, which apps listen and route where (`sf-links status`).
- [x] The connections view in the dashboard.
- [x] VPN port forwarding (ProtonVPN/PIA via gluetun) kept in sync with qBittorrent's listening port.
- [x] Tunnel health in the dashboard (up/down, exit address, country); the anvil screen shows up/down.
- [x] Jellyfin client discovery on the LAN (UDP 7359) when `JELLYFIN_BIND=lan` (host responder).
- [ ] DLNA for Jellyfin (a plugin since 10.9; needs multicast, so host networking or a relay).
- [x] Local DNS with ad blocking (AdGuard Home / Pi-hole): `jellyfin.home` instead of IP:port.
- [x] HTTPS inside the LAN with Caddy's internal CA (`https://jellyfin.home`, no public domain needed).
- [x] Single sign-on (Authelia) in front of Caddy: the *arr UIs without SSH tunnels.
- [x] With SSO, switch the *arr apps to trust it (one login instead of SSO + their own): ARR_AUTH=sso.
- [x] A local name for the dashboard (allowed host + the proxy secret on the dns module's Caddy site).
- [x] Publishing without port forwarding: Cloudflare Tunnel (`cftunnel`). Tailscale Funnel: later.
- [x] Dynamic DNS for home connections whose public address changes (`ddns`: DuckDNS, Cloudflare).
- [x] Full IPv6 in the firewall and the VPN.

## Media

- [x] Local media library database, independent of Jellyfin and Navidrome, updated by itself:
  - a SQLite catalog of every movie, episode, album and track under `MEDIA_ROOT`: title, year,
    season/episode, artist/album, file, size, duration, resolution, video/audio codecs, audio and
    subtitle languages (ffprobe), plus the *arr IDs (TMDB/TVDB/MusicBrainz) when known;
  - updated on import through Sonarr/Radarr/Lidarr webhooks (import, upgrade, delete), set up by
    `medialink`; a folder watch catches files added by hand; a nightly rescan catches the rest;
  - a CLI (`medialib search`, `stats`, `missing-subs`), a JSON API on localhost, CSV export; backed
    up with the rest.
- [x] Library numbers in the dashboard.
- [x] A library search page in the dashboard (the Media panel's Library tab).
- [x] The wanted list: add a title to the catalog and it gets downloaded (medialib `want`, dashboard box).
- [x] Navidrome (music server for `MEDIA_ROOT/music`, Subsonic apps), wired like Jellyfin.
- [x] Pin media images per app (`MEDIA_IMAGE_<APP>`), plus a weekly update check that restarts nothing.
- [ ] A tested set of image versions per release (needs CI runs against the real images).
- [x] Disk-space guard: pause downloads when the disk is nearly full.
- [ ] Optional cleanup of old watched media (Maintainerr / Janitorr).
- [x] Download schedules (bandwidth by time of day) and seeding ratio/time limits.
- [x] Bazarr wiring (subtitle languages, Sonarr/Radarr connections).
- [x] Quality profiles from TRaSH guides (Recyclarr): `RECYCLARR=1080p|2160p`.
- [x] Unpackerr for archived releases.
- [ ] Tdarr to re-encode the library and save space.
- [x] The Intro Skipper plugin (`JELLYFIN_INTRO_SKIPPER=yes`).
- [x] Jellystat (statistics): `jellystat` in `MEDIA_SERVICES`.
- [x] Collections: Jellyfin's own (`JELLYFIN_AUTO_COLLECTIONS`). Kometa itself only works with Plex.
- [x] Books and audiobooks: Audiobookshelf.
- [~] Readarr: dropped. Upstream retired it in 2025 (no maintained metadata server). Audiobookshelf covers
      audiobooks and podcasts; revisit if a maintained fork appears.
- [x] Wizard questions for the new options (Jellyfin on the LAN, VPN tunnels; the GPU is detected).

## The catalog: what you have, what you want, what exists (medialib)

The catalog grows from "the files you have" into "the titles you care about", connected with
Jellyseerr both ways. In this order:

- [x] Titles with a status: **have it** (the file is here), **wanted** (asked for, being searched or
      downloaded), **known** (it exists and is recorded, but you chose not to download it), **unavailable**
      (wanted, but no release was found). Library files link to their title.
- [x] `medialib know TITLE`: record a title without downloading it; `medialib want ID` turns a known title
      into a wanted one (and back).
- [x] Film series filled in by themselves: for every movie you have, the rest of its collection (TMDB
      collections with `MEDIALIB_TMDB_KEY`, else Radarr's collections) as "known".
      `medialib related TITLE`: prequels and sequels, with what you have. Shows: the seasons you miss.
- [x] Jellyseerr → catalog: every request (read from Jellyseerr's API at each sync, no webhook to set up) (movie or show, and who
      asked) lands on the wanted list. Jellyseerr sends it to Radarr/Sonarr itself: the catalog only records
      it, and ticks it off when the file arrives.
- [x] Catalog → Jellyseerr: with Jellyseerr installed, a movie or show you want becomes a Jellyseerr request
      (one list for the family, its approvals if used). Albums go to Lidarr directly (Jellyseerr has no music).
- [x] Franchises: type a name ("MCU", "Star Wars", "Dune") and get every film and show in it, in release
      order, each marked have it / wanted / known; tick the ones you want and they are requested. From TMDB:
      its collections (one film series), keywords (a whole universe: films AND shows, e.g. the MCU) and
      production companies; needs `MEDIALIB_TMDB_KEY`. CLI (`medialib franchise NAME`) and dashboard.
- [x] The dashboard view of all this: search your library, find new titles (posters), the wanted list,
      related titles and franchises, with checkboxes to request. (Search, posters through the dashboard and
      the library search are started.)
- [x] MCP tools for the catalog (search, want, franchise), so an agent can do it for the user.

## Catching breakage before a release (lessons from 1.7–1.9)

Every real bug of 1.7–1.9 got past the unit tests and was only found on a VM. In order:

- [x] VM end-to-end test of the media stack (media, medialink, medialib, Seerr, Bazarr, Jellystat): the release
      workflow's media job. It caught Seerr 3.x's setup failing on fresh installs. Still to add: links with EXPOSE_*.
- [x] VM upgrade test: the previous release set up first, then this one run over it (caught: 1.8.0's
      /etc/serverforge 0700). `E2E_UPGRADE_FROM=VERSION`; the release workflow upgrades from the tag before.
- [ ] A tested set of pinned image versions per release (many apps still use :latest; Jellyseerr's image
      went stale silently), checked by the media VM test; `sf-image-updates` proposes the next set.
- [x] Lint: flag `run_x ... ||` in tests (bash ignores errexit there; a module dying in a real run passes): tools/lint-tests.py.
- [x] Long-running services restart when their code changes (all of them; a lint check keeps it so).
- [x] Dashboard screenshot tests in CI (desktop + phone, light + dark), compared for layout breakage: `tests/test_dashboard_layout.sh`.

## More for the media stack

- [x] A notification when a wanted title arrives (sf-notify + the catalog).
- [x] Import a watchlist into the catalog (Letterboxd, Trakt, IMDb lists).
- [x] "Upcoming": wanted titles not released yet, with their dates (dashboard and app).
- [x] Subtitle providers set up where they need no account (`BAZARR_PROVIDERS=auto`).

## Access from outside

- [x] Cloudflare Tunnel with hostnames from the config (`CFTUNNEL_HOSTS="jellyfin seerr"`), set through
      Cloudflare's API instead of its dashboard.
- [x] Tailscale as a one-setting option for private remote access (`VPN_TYPE=tailscale`: routes, apps served on the tailnet's HTTPS name, split DNS for the home names).
- [x] Sharing with family: People in the app adds them (account, password, a keyfile as a QR code); their Jellyfin/Seerr/Navidrome accounts come on first use.

## The app and its gateway (serverforge-app)

- [x] Behind `sso`, the *arr apps showed their own login after Authelia: `ARR_AUTH=sso` (External, only where
      Authelia guards them and they are not exposed).
- [x] A release signing key for the APK, and GitHub releases with the APKs (app 0.2.0).
- [x] Jellyfin opens signed in (app 0.2.0).
- [x] Family accounts get their own Jellyfin user (made on first use).
- [x] Android share sheet: share a title from any app → "want" it (app, unreleased).
- [x] Audiobookshelf opens signed in from the app.
- [x] Alerts as notifications in the app (a background check with a read-only watch token).
- [x] Several keyfiles per server on one phone (two people sharing a tablet): one entry per server and user.

## Dashboard

- [x] Installable on a phone (web app manifest, icon, offline page).
- [x] Two-factor login, or behind the single sign-on (sso module): `DASH_AUTH="sso"` (Authelia, with `SSO_2FA`).
- [x] A log of what was done from it (it can request downloads now): who, what, when.
- [x] History: CPU, memory, disk and traffic over 30 days (the gateway samples them; the app draws them).

## Operations (more)

- [x] An off-site backup wizard (Backblaze B2 / S3 / a friend's server over SFTP), with the cost estimate: the app's
      Backups screen, `POST /api/v1/backups/target`, then plan, approve, apply.
- [x] Split the largest files (medialink ~950 lines, setup.sh ~650, dashboard app ~1150): medialink in `lib/medialink/`, the dashboard's collectors in `dashboard/`; setup.sh ~600.
- [ ] Split `gateway/sf-gateway` (~1950 lines) into a package installed next to it (routes, add-ons, SSH relay, history).
- [ ] A small documentation website with screenshots of the dashboard.

## Storage and power

- [x] mergerfs + SnapRAID as an alternative to mdadm (mixed disk sizes, the usual media-server setup).
- [ ] ZFS / btrfs snapshots (roll back a bad change or a deleted folder).
- [ ] An SSD cache for downloads, moved to the big disks on import.
- [x] UPS support (NUT) with a clean shutdown.
- [x] Disk spindown when idle (hd-idle / hdparm), aware of the pool and SnapRAID: `POOL_SPINDOWN`.

## Security

- [x] SSH 2FA (TOTP), with the same lockout guards (`ssh2fa`).
- [x] CrowdSec as an alternative to fail2ban (shared blocklists). Caddy logs: later (Caddy keeps no access log yet).
- [x] A Docker socket proxy for Portainer (`DOCKERUI_ACCESS=readonly`; managing Docker needs writes, so full access stays the default).
- [x] A weekly digest of available container updates (sf-image-updates).
- [x] Unattended container updates with rollback (`sf-app-update`, from the app, `DOCKER_AUTO_UPDATE`).

## Operations

- [x] `setup.sh --status`: system, health problems, connections, containers, pending steps.
- [x] Versions of every installed app in `--status` (and whether a newer image is downloaded).
- [x] Drift detection: `setup.sh --drift`, an sf-health alert and an MCP tool.
- [x] Removing a module cleanly (`--remove media`), for the app-like modules.
- [x] Periodic restore test of the backups (restore a sample, compare checksums).
- [x] Config templates for common setups (`setup.sh --template NAME`).
- [ ] Several servers from one config (an inventory).
- [x] Encrypted `config.env` (sops / age), so it can be committed to git: `setup.sh -c config.env.age`.
- [x] Disaster recovery: rebuild a dead server from its backups + `config.env` (`--rebuild`); also the way to move to new hardware.
- [ ] A web version of the wizard inside the dashboard.

## More apps

- [x] Vaultwarden (passwords), Paperless-ngx (documents), Syncthing (`apps` module).
- [x] Home Assistant (the homeassistant add-on).
- [x] Forgejo (git) in `apps`.

## AI agents

- [x] An MCP server around `setup.sh --json` (list modules, dry run, run, steps), enforcing
      dry-run-before-run in the tool itself.
- [x] A JSON Schema for the `--json` reports, checked in CI.
- [ ] `--json` for the wizard's questions.
- [x] An end-to-end test of the agent workflow on a VM (`tests/vm/agent.py`, run by `tests/vm/e2e.sh`).

## Anvil

- [x] The console banner shows the Anvil name (getty drop-ins with `--issue-file`; `/etc/issue`, a
      conffile dpkg cannot divert, is left alone).
- [x] Backups, tunnels, health and the GPU in the anvil screen.
- [x] The anvil logo in the dashboard header, and a fastfetch config that uses it (neofetch is unmaintained).

## Platforms and testing

- [x] VM end-to-end tests in CI (a cloud image under QEMU/KVM): `tests/vm/e2e.sh`, on release tags.
- [x] Make the wizard, iptv, cloud and dashboard tests independent of the machine they run on (all green as a normal user).
- [x] Fix shellcheck 0.12's SC2337 warnings (clean with 0.9 in CI and 0.12).
- [x] Ubuntu 24.04 VM runs (`E2E_OS=ubuntu2404`, in the vm-e2e matrix).
- [x] RHEL-family VM runs (`E2E_OS=alma9`, in the vm-e2e matrix; EPEL enabled for fail2ban and msmtp).
- [ ] ARM64 (Raspberry Pi) runs.
