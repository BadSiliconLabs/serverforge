# TODO

Ideas and known gaps, grouped by area and roughly ordered by value within each group.
**Bold** items are the ones I'd do next. Done items move to CHANGELOG.md.

## Release

- [ ] **Release 1.5.0**: agent support (`--json`, AGENTS.md, skill), Jellyfin on the LAN, VPN tunnels
      per app, the medialink fixes. All committed on `main`, not yet tagged.
- [ ] Decide the CI trigger policy (today: every push and PR). Options: PRs + tags + manual only.

## Networking: the connection manager

- [ ] **Named host connections**: `NET_LINKS="lan=wlan0 wan=eth0"`, so the rest of the config talks
      about `lan` / `wan` instead of interface names or addresses (which DHCP can change).
- [ ] **Per-app ingress**: `EXPOSE_jellyfin="lan wan"` lets an app be reachable on chosen connections
      only. Enforce it per interface in the DOCKER-USER chain (Docker bypasses ufw), so it survives
      address changes.
- [ ] **Multi-uplink return routing**: replies leave through the connection the request came in on
      (connmark + `ip rule fwmark` + one routing table per link). Without it, a public request on
      `wan` answered via the `lan` default route is dropped. This is the core of the "connection
      manager".
- [ ] Per-app egress through a host connection (`MEDIA_ROUTES="sonarr=link:wan"`), next to today's
      `app=<tunnel>`.
- [ ] A `connections` view: links, addresses, which apps listen and route where (CLI + dashboard).
- [ ] VPN port forwarding (ProtonVPN/PIA via gluetun): keep qBittorrent's listening port in sync
      with the forwarded port (better speeds and seeding).
- [ ] Tunnel health in the anvil screen and the dashboard (up/down, exit address, country).
- [ ] Jellyfin client discovery on the LAN (UDP 7359) and DLNA, when `JELLYFIN_BIND=lan`.

## Media

- [ ] **Local media library database**, independent of Jellyfin and Navidrome, updated by itself:
  - a SQLite catalog of every movie, episode, album and track under `MEDIA_ROOT`: title, year,
    season/episode, artist/album, file, size, duration, resolution, video/audio codecs, audio and
    subtitle languages (ffprobe), plus the *arr IDs (TMDB/TVDB/MusicBrainz) when known;
  - updated on import through Sonarr/Radarr/Lidarr webhooks ("On Import", "On Upgrade",
    "On Delete"), set up automatically by `medialink`; an inotify watch catches files added by hand;
    a nightly full rescan catches anything missed;
  - read it with a CLI (`medialib search`, `medialib stats`, `medialib missing-subs`), a JSON API on
    localhost, and a page in the dashboard; export to CSV;
  - backed up with the rest; it survives a Jellyfin or Navidrome reset, and can rebuild their
    libraries' metadata choices (watched state is theirs).
- [ ] **Navidrome module** (music server for `MEDIA_ROOT/music`, Subsonic apps), wired like Jellyfin.
- [ ] Pin the media images (today `:latest`) with a tested set per release, plus an "update check"
      that tells you what is newer. The qBittorrent 5 login change broke installs silently.
- [ ] Bazarr wiring (subtitle languages, Sonarr/Radarr connections).
- [ ] Quality profiles from TRaSH guides (Recyclarr), so the *arrs pick sensible releases.
- [ ] Unpackerr for archived releases.
- [ ] Jellyfin hardware transcoding switched on through its API when a GPU is present.
- [ ] Books and audiobooks (Audiobookshelf, Readarr).
- [ ] Wizard questions for the new options (Jellyfin on the LAN, VPN tunnels).

## Security

- [ ] Notifications for the things that matter: failed backups, degraded RAID, SMART warnings, failed
      units, a tunnel down, fail2ban bans (ntfy / e-mail / Telegram).
- [ ] SSH 2FA (TOTP) as an option, with the same lockout guards.
- [ ] CrowdSec as an alternative to fail2ban (shared blocklists, works with Caddy logs).
- [ ] A Docker socket proxy for anything that needs the socket (Portainer today).
- [ ] Unattended container updates with rollback (or at least a weekly digest of available updates).
- [ ] Periodic restore test of the backups (restore a sample, compare checksums).

## Operations

- [ ] `serverforge status`: one command for the state of every module (what is configured, drift
      from config.env, pending steps, versions).
- [ ] Drift detection: `-n` reports what a re-run would change because someone edited a managed file.
- [ ] Removing a module cleanly (`--remove media`): containers, units, files it created.
- [ ] Uptime/health page for the services (or wire Uptime Kuma).
- [ ] Log shipping option (Loki/journal-remote) for several servers.

## AI agents

- [ ] An MCP server around `setup.sh --json` (tools: list modules, dry run, run, steps), so agents
      without a shell can use it and the dry-run-before-run rule is enforced by the tool itself.
- [ ] A JSON Schema for the `--json` reports, checked in CI.
- [ ] `--json` for the wizard's questions, so an agent can fill a config the same way a person does.
- [ ] An end-to-end test of the agent workflow (dry run, approval, run) on a VM.

## Anvil

- [ ] The console banner (`/etc/issue`) renamed safely on Debian/Ubuntu (a dpkg diversion, tested
      against base-files upgrades).
- [ ] Services, backups and tunnels in the anvil screen (last backup age, tunnel status).
- [ ] The anvil logo in the dashboard header, and a fastfetch/neofetch config that uses it.

## Platforms and testing

- [ ] **VM end-to-end tests** in CI (a cloud image under QEMU/KVM, like the manual test on forge01):
      catches what mocks miss, as the qBittorrent 5 and container-name bugs showed.
- [ ] Make the wizard, iptv and cloud tests independent of the machine they run on (they fail on a
      desktop with no `docker compose`/root; they pass in CI).
- [ ] Fix shellcheck 0.12's new SC2337 warnings (12, all in tests) and pin the shellcheck version.
- [ ] Ubuntu 24.04 and RHEL-family VM runs; ARM64 (Raspberry Pi) support.
