# Changelog

## 1.11.1: Seerr set up on fresh installs again, AlmaLinux (EPEL), Jellystat, collections, upgrade and media VM tests

### Added
- The media stack end to end on a fresh VM (`E2E_MODULES` with media, medialink, medialib; `E2E_EXTRA_CONFIG`,
  `E2E_MEM`, `E2E_CPUS`): Jellyfin set up, every container up, Seerr set up, the catalog answering. A job of the
  release workflow.
- The upgrade test: `E2E_UPGRADE_FROM=VERSION tests/vm/e2e.sh` sets that release up first (its signed tarball
  from GitHub, the signature checked) and runs this code over it; the release workflow does it from the release
  before. From 1.10.0 and from 1.11.0 to now: both pass, also with nas, caddy, dashboard, gateway and backup.
- `JELLYFIN_AUTO_COLLECTIONS` (default yes): films of a series go into their collection by themselves ("Dune
  Collection", from TMDB), in every movie library, also ones made by hand; their other options are kept.
- Jellystat (`jellystat` in `MEDIA_SERVICES`): who watched what, and when, from Jellyfin. Its own Postgres
  (started first, with a health check; the database password and token secret made once, root-only in an env
  file), on 127.0.0.1:3003 and as `jellystat.<DNS_DOMAIN>` at home. medialink sets it up in its own order (the
  admin first, `JS_USER` / `JS_PASS` in `/etc/serverforge/media/credentials.env`; then the Jellyfin connection,
  with an API key of its own named Jellystat) and starts its first sync.
- The VM end-to-end test runs on AlmaLinux 9 too (`E2E_OS=alma9`; the release workflow runs Debian 12,
  Ubuntu 24.04 and AlmaLinux 9), with the wider module set as well (nas, caddy, dashboard, gateway, backup).

### Fixed
- Seerr's automatic setup failed on every fresh install ("No hostname provided"): a new Seerr reports its media
  server as 4 (not configured), which medialink took for "already chosen" and left the Jellyfin address out.
  Setups made before still worked, so only a new VM run found it. Fresh installs fell back to the manual wizard.
- fail2ban (and msmtp for the notify module) on AlmaLinux, Rocky and RHEL: they come from EPEL, which is now
  enabled for them (`epel-release`, from the distribution's own extras). Found by the AlmaLinux 9 VM run.
- `tests/test_gpu.sh` failed on Ubuntu (CI since 1.10.0): the machine's OS overrode the one the test asked for.

## 1.11.0: updates with rollback, one look for the app and the dashboard, Jellyfin themes, off-site backups from the app, Tailscale, Ubuntu 24.04 tested

### Changed
- The dashboard and the app share one look: `design/tokens.json` holds the colours (light and dark), the
  ember gradient, the chart colours, the corner radii, the heading font and a colour per app;
  `tools/tokens.py` writes them into the dashboard's stylesheet and the app's `tokens.dart`, and checks
  the contrast (4.5:1) in both themes. The dashboard now looks like the app: warm charcoal with the
  ember accent, Space Grotesk headings (shipped with it, SIL OFL), a status card at the top of the
  overview, ring gauges for CPU, memory and disk, the ember anvil, pill-shaped navigation, filled cards,
  and a coloured initial for each app.

### Added
- The VM end-to-end test (`tests/vm/e2e.sh`) also goes through the agent workflow: an MCP client
  (`tests/vm/agent.py`) drives the MCP server on the VM as an AI agent would (list, status, dry run with its
  token, apply), checks the refusals (no dry run, a token used twice, a config changed after its dry run)
  and that the change is made. `E2E_PORT` / `E2E_NEWPORT` choose the host ports.
- The VM end-to-end test runs on Ubuntu 24.04 too (`E2E_OS=ubuntu2404`; the release workflow runs both),
  starting from the image's own `ubuntu` user so that serverforge makes the admin itself.
- The dashboard shows how busy the GPU is (the busiest engine, the video engine that transcodes, its
  temperature) next to its model. A small root service, `serverforge-dash-gpu`, samples it every 5 s into a
  file the dashboard reads (`intel_gpu_top` needs root for Intel; AMD's sysfs and `nvidia-smi` for the
  others); it is set up only when the gpu module recorded a GPU. `anvil` shows it too
  (`/run/serverforge-gpu/load.json`, readable by everyone: nothing secret in it).
  The app's overview shows it too (`gpu` in `/api/v1/status`).
- An encrypted config: `setup.sh -c config.env.age` (age; recognised by its header too) is decrypted in
  memory (`/dev/shm`, 0600) for the run and removed after, also when the run fails; the identity is
  `~/.config/serverforge/age-identity.txt` (root's) or `SF_AGE_IDENTITY`. So a config can live in git.
- Config templates: `./setup.sh --template NAME` prints a ready config for a common setup (`minimal`,
  `docker-host`, `home-media`, `family-cloud`, `media-tv`); `--template list` (and `--json`) lists them; the
  MCP server has them too (`templates`). A
  test keeps each one's modules and settings real (no typo silently ignored) and dry-runs it.
- `POOL_SPINDOWN="20"`: the pool's spinning disks (data and parity; never an SSD or the system disk) spin
  down after that many idle minutes, with hd-idle; `no` turns it off again.
- Uptime Kuma in the apps module (`APPS="... uptime"`): is every app up, since when, how fast, with alerts.
  Host networking on port 3002, so its monitors reach the apps at `http://127.0.0.1:<port>` (the manual
  steps list each one); behind the single sign-on at home and on localhost by default, because its first
  visitor creates the admin.
- Backups in the app: the backup script writes how each run went (`/var/lib/serverforge/backup/status.json`:
  snapshots, the latest, the size; no secrets); `/api/v1/backups` adds where they go (the kind of repository
  and its host or path, never a password or key), whether that is off-site, the last result and the next run.
  The app's Backups screen shows it, and while the backups stay on this machine, what a copy elsewhere costs;
  `sf-gateway backups` and the MCP tool `backups` give the same.
- Off-site backups from the app: a short wizard (Backblaze B2, S3 storage, or a friend's server over SFTP).
  The storage's keys go into a block of their own in `/etc/restic/env.local` (root-only; your own lines
  stay) and are never answered or audited; `RESTIC_REPOSITORY` then changes through the usual plan,
  approve, apply. For SFTP the server makes a key of its own (`/root/.ssh/serverforge-backup`), shows its
  public half to add on the friend's server, records that server's host key only once you pick the
  fingerprint they read out, writes an ssh alias (`serverforge-backup`, strict host key checking) and tests
  a login before anything changes. `POST /api/v1/backups/target`, admins only, audited.
- `JELLYFIN_INTRO_SKIPPER="yes"`: the Intro Skipper plugin with its own catalog, in one setting ("Skip intro" in
  Jellyfin's players). Verified on the VM: 12.0.8.0, for Jellyfin 12.4, active.
- `RECYCLARR="1080p"` / `"2160p"`: the TRaSH guides' quality profiles and custom formats in Sonarr and Radarr,
  through Recyclarr (its own templates, the API keys from a 0600 env file, never in its YAML), synced at once
  and every day; Jellyseerr's requests use those profiles. Verified on the VM: Sonarr got "WEB-1080p" with 37
  custom formats, Radarr "HD Bluray + WEB" with 41.
- Subtitles out of the box: Bazarr gets the providers that need no account (subtitles inside the files,
  YIFY, TVsubtitles, Subf2m) while none are chosen (`BAZARR_PROVIDERS="auto"`); a list sets
  exactly those; `none` leaves them to you. The manual steps suggest one with an account for better matches.
- Cloudflare Tunnel hostnames from the config: `CFTUNNEL_HOSTS="jellyfin=watch.example.com seerr"` (with
  `CFTUNNEL_ZONE` and `CFTUNNEL_API_TOKEN`) sets the tunnel's public hostnames to exactly that list through
  Cloudflare's API and creates their DNS records (proxied CNAMEs to the tunnel); a record that exists for
  something else is never overwritten; hostnames taken out are unpublished and the records serverforge
  made removed. The account and tunnel come from the tunnel token; the API token is kept root-only and
  sent from a 0600 file, never on a command line.
- A layout test for the dashboard (`tests/test_dashboard_layout.sh`): every view at phone and desktop width,
  light and dark, must fit the screen (no sideways scrolling, nothing sticking out), with a screenshot of each.
  It needs playwright (`tests/layout/`); CI installs it, elsewhere the test is skipped.
- Tests: a module run inside `&&`, `||` or `if` has errexit off (bash ignores `set -e` there, even when the
  helper sets it), so a failure halfway through passed unnoticed; 14 such calls rewritten, and
  `tools/lint-tests.py` (part of the lint step) keeps it so. Two tests no longer leave their servers running.
- Tailscale, much more than a login (`VPN_TYPE="tailscale"`): installed from Tailscale's signed repository
  (instead of its install script, on Debian and Ubuntu); `TAILSCALE_ROUTES="lan"` (your home network from
  anywhere), `TAILSCALE_SERVE="jellyfin seerr"` (the apps on the tailnet's HTTPS name, each on its port),
  `TAILSCALE_SSH`, `TAILSCALE_EXIT_NODE`, `TAILSCALE_HOSTNAME`; a server already in the tailnet only gets
  its settings changed; the key is kept root-only (`/etc/serverforge/tailscale/authkey`) and given as a
  file; the firewall opens on `tailscale0`; the manual steps say what the admin console must do (approve
  routes, MagicDNS and HTTPS, split DNS for the home names) and give the apps' addresses.
- `DASH_AUTH="sso"`: the dashboard at home (`https://dashboard.<DNS_DOMAIN>`) signs in with the single
  sign-on (Authelia, with its second factor if `SSO_2FA="yes"`) instead of its own password; Sign out is
  Authelia's. The user is believed only from Caddy's guarded home site, which proves itself with a second
  secret of its own (the public `DASH_DOMAIN` site and the SSH tunnel cannot); those keep the password.
- The dashboard keeps a log of what was done from it: sign-ins (and failed ones, with the address),
  sign-outs, and every request to the media catalog with its title and result; System > What was done
  here, or `/api/audit`. It lives in the service's own state directory (`/var/lib/serverforge-dash/`,
  0600, the newest ~2000 entries), the only place the sandboxed dashboard may write.
- The dashboard can be installed on a phone ("Add to home screen"): a web-app manifest, the ember anvil
  as its icon (maskable too), the status bar in its colours, and an offline page when the server does not
  answer. Its service worker keeps only that page (and its style, logo and font); the dashboard's data is
  never stored on the phone. Needs HTTPS (`DASH_DOMAIN`) or the SSH tunnel (localhost).
- MCP tools for the new features: `jellyfin_themes` and `action=theme` in `plugins_preview` /
  `plugins_change`; `app_updates`, `app_update_preview`, `app_update` (updates with rollback, behind an
  approval token like every change); `history`, `people`, `audit` from the app's gateway (read only).
  `sf-gateway history [HOURS]`, `sf-gateway user list --json` and `sf-gateway audit N --json` give the
  same on the command line. Every tool: `docs/mcp.md`.
- Documentation: `docs/mcp.md`, `docs/updates.md`, `docs/jellyfin-themes.md`, `docs/design.md`.
- Themes for Jellyfin (plugins module): `sf-plugins themes jellyfin` / `sf-plugins theme jellyfin ID`,
  `JELLYFIN_THEME`, and from the app (Server > Plugins > Jellyfin theme). Forge is serverforge's own look
  (from `design/tokens.json`, so Jellyfin matches the app and the dashboard; nothing loaded from outside):
  an ember glow, Space Grotesk headings (inlined), a frosted header and menu, cards that lift and glow,
  title pages with the backdrop fading in, an ember Play button, the player with an ember seek bar, a
  sign-in page with the anvil;
  ElegantFin and Finimalism are community themes, each pinned to a release and its SHA-256, with what it
  loads from outside (fonts, images) shown before you apply it; a theme of your own from an https address
  needs its SHA-256. A theme's `@import` of other style sheets is dropped (they could change at any time).
  Your own Custom CSS stays, after the theme (so it wins). Jellyfin's own dashboard (settings) keeps its
  look: Jellyfin 12 does not load Custom CSS there. The TV and phone apps keep their own look.
- App updates with automatic rollback: `sf-app-update <container>` (installed by the docker module)
  recreates one of serverforge's apps on the newer image the weekly check already downloaded (only
  containers whose compose file says "managed by serverforge"). If it does not come up running (and
  healthy, if it has a health check) and stay up without restarting, within 90 seconds, the old image gets
  its name back and the app runs on it again; it says so, with the new one's last log lines. The app does
  this from the container's page (`POST /api/v1/containers/<name>/update` starts it in the background,
  `GET` the same path says how it is going; admins only, audited). It waits longer for an app whose health
  check needs longer (its start period plus two intervals).
- `DOCKER_AUTO_UPDATE="yes"`: the weekly check also updates the apps it found newer images for, each
  going back to its old image by itself if the new one fails, and tells you what was updated and what
  went back (off by default).
- The weekly image check (`sf-image-updates`) keeps the image each app runs as
  `serverforge-rollback/<container>:previous` before it pulls (dropped again when nothing newer came):
  with Docker's containerd image store the old image is otherwise deleted as soon as the pull takes its
  tag, and there is nothing to go back to. An update whose old image is gone is refused.
- History: the gateway samples CPU (load per core), memory, disk and network every 5 minutes and keeps 30
  days; `/api/v1/history?hours=6|24|168|720` returns them averaged into at most 288 points, and the app
  draws them (Overview > History).
- Immich on an NVIDIA card: video transcoding with NVENC and machine learning on the card (Immich's CUDA
  image), both through Docker's GPU request.
- People from the app (admins): `/api/v1/users` adds someone (family or admin) with a generated password
  and the keyfile for their phone, shown once (the app shows it as a QR code to scan), makes a keyfile for
  another device, gives a new password (signed out everywhere), revokes a device, removes someone. Not
  your own password or account from there. Audited.

### Fixed
- A dry run with the gateway module failed on a machine without `jq` yet (Debian's cloud image): the
  gateway module now installs it like the others, and its dry run does not need it.
- The user module could not create the admin on Ubuntu: Ubuntu ships an `admin` group, and `useradd admin`
  refuses to make it again. The admin now gets that group as its own. Found by the new Ubuntu 24.04 VM run.
- `setup.sh --status` stopped before answering whenever `sf-health` found a problem (or a link was down):
  exactly when it is needed. The app's overview then showed no apps. It now answers with the problems.
  It also stopped on a container whose image name no longer resolves (pruned, or its tag moved), and its
  text counted an app whose version is "1" as an update ready.

## 1.10.0: the app's gateway, add-ons (Minecraft, Home Assistant), plugins, SSH from the app, NVIDIA, IPv6, signed releases

### Changed
- The two largest files are split: medialink's helpers and each app's wiring are in `lib/medialink/`
  (base, downloads, arr, apps; the module keeps its settings and the order things run in), and the
  dashboard's readers of the system and of Docker are in `dashboard/sysinfo.py` and `dockerinfo.py`.
  Nothing changes in what they do.

### Added
- One login for the *arr apps (`ARR_AUTH="sso"`): Sonarr, Radarr, Lidarr and Prowlarr trust the single
  sign-on in front of them (External authentication) instead of asking for their own login after
  Authelia's. Only for the apps the sso module guards and that answer on 127.0.0.1 only (an `EXPOSE_<app>`
  keeps the app's own login, with a warning). `ARR_AUTH="forms"` (the default) turns their logins back on.
- IPv6 in the firewall: ufw is made to filter IPv6 too (`IPV6=yes`; with "no" every service would have
  been open over IPv6), `FW_ALLOW_FROM_LAN=auto` adds the LAN's IPv6 prefixes next to its IPv4 subnet,
  and firewalld rules use the right family for each prefix.
- IPv6 in the WireGuard tunnel (`WG_ADDRESS6`: `auto` for a unique local /64 of this machine's own, or
  your own prefix): the server's IPv6 address, forwarding and NAT66 for the tunnel's subnet (router
  advertisements still accepted on the uplink, so the server keeps its own IPv6 route), an IPv6 address
  for every client with the same host number as its IPv4 one (existing clients updated: import their
  configs again), and the tunnel's and the LAN's IPv6 prefixes in split-tunnel clients' routes.
- Per-app egress through a connection: `MEDIA_ROUTES="sonarr=link:wan"` sends an app's own connections out
  through one of `NET_LINKS` (next to `app=<tunnel>` for a VPN). sf-links looks the container's addresses
  up every round (they change when it restarts) and marks its new connections for that link's routing
  table; traffic to the LAN and the other containers keeps its usual way. `sf-links status` shows it.
- NVIDIA GPUs (`GPU_NVIDIA`: auto when there is no Intel/AMD GPU, yes, no; or `GPU_DEVICE` naming the
  card): the driver (Debian: `nvidia-driver` from contrib/non-free, with a clear message when those are
  not enabled; Ubuntu: `ubuntu-drivers`), NVIDIA's container toolkit from its signed repository (Docker
  gets the nvidia runtime), and what NVENC/NVDEC can do by the card's generation (AV1 encoding from Ada,
  AV1 decoding from Ampere). Jellyfin gets the card through Docker's GPU request and NVENC with exactly
  those codecs. A new driver asks for one reboot (manual step), then the next run records the card.
- Signed releases and an installer that checks them: `tools/release.sh VERSION` builds the tarball,
  SHA256SUMS and an SSH signature of it (`ssh-keygen -Y`, namespace `serverforge-release`); `install.sh`
  (`curl ... | sudo bash`) carries the release key (`keys/release.allowed_signers`), refuses a tarball
  or SHA256SUMS that does not match or a signature by any other key, and only then unpacks to
  `/opt/serverforge` (your config kept, the replaced version in `/opt/serverforge.previous`).
- The app's background check: `POST /api/v1/me/watch` gives a device a read-only watch token (status and
  alerts only, 90 days, one per device, gone with the device) for alerts on the phone and its home-screen
  widget, so the full sign-in never runs in the background.
- The NAS shares in the app, read-only (admins): `/api/v1/files` lists the shares, a share's folders
  (nothing outside it: `..` and links out are neither shown nor followed) and sends a file. Audited.
- The `homeassistant` add-on: Home Assistant (pinned) on your LAN (or host networking for discovery),
  USB sticks (Zigbee, Z-Wave) passed in, its configuration in the server's backups. Its panel: status
  (version, address, whether the owner account exists yet, integrations), start/stop/restart, check the
  configuration before a restart, the integrations set up, backups (back up, restore with the replaced
  configuration kept aside, delete), the log, and its settings.
- MCP: `addons_list`, `addon_panel`, `addon_read` (status, logs, a list's source) and `addon_preview` /
  `addon_run` (an action, only with its preview's token: same action and input, once, 30 minutes).
- Add-on lists can offer a download: the list's download action prints the item's file, the gateway
  checks it and streams it; the app saves it on the phone.
- Minecraft: automatic backups (`MINECRAFT_BACKUP_SCHEDULE`, daily by default) and restarts
  (`MINECRAFT_RESTART_SCHEDULE`), a message when a player joins or leaves (`MINECRAFT_NOTIFY_JOINS`,
  through the notify module), game mode per player, and backups downloaded to the phone.
- Add-ons from Git, from the app (Apps > Add-ons > Add from Git) or the gateway API: a preview fetches
  the repository (https only, no submodules, no symbolic links, at most 300 files and 5 MB) and shows
  every file and the commit; the install takes that preview's token (once, 30 minutes) and puts exactly
  those files in `/etc/serverforge/addons/<name>`, root's and not writable by others, with where they came
  from (`.source.json`); an update keeps the version it replaces in the backups. Installing does not turn
  it on: the app then shows its settings and "Turn it on", reviewed like any change. Your own add-ons
  can be removed (once they are out of `MODULES`).
- Fixed: a plan made for some modules (`/api/v1/plan` with `modules`) was applied to the whole config;
  it now applies exactly the modules it showed. Add-on settings in the app plan and apply only their
  add-on. The gateway keeps the config file's owner and mode when it rewrites it.
- Add-ons: modules that live in a folder of their own, shipped in `addons/<name>/` or your own in
  `/etc/serverforge/addons/<name>/` (root's, and not writable by anyone else, or they are skipped: they
  run as root). Each has `module.sh` (a module like any other: turn it on in `MODULES`, it runs after the
  built-in modules and before backup, `--remove` works), `addon.json` (its panel in the app: a status,
  buttons with an icon, the states they fit, an input with its pattern and a confirmation, a log) and
  `actions/<id>` (what the buttons run, through the gateway, as root: only the actions addon.json lists,
  with input its pattern allows; audited). The app draws the panel from addon.json, so an add-on gets
  new controls without a new app. See `addons/README.md`.
- Add-on panels have tabs of blocks: the status, groups of buttons, lists filled by an action with what
  can be done to each item (a menu, or a switch), a console (the log, live, and a command line), and
  settings of serverforge's config that the app edits and sends through the usual review and apply.
  Inputs can be a line of text (with its pattern) or a choice (one of its options).
- The `minecraft` add-on: a Minecraft Java server in a container (vanilla, Paper, Purpur, Fabric,
  Quilt, Forge, NeoForge or Spigot; `itzg/minecraft-server`, pinned), on your LAN, with a whitelist and
  operators from the config, its world in the server's backups. Its panel in the app: the status (players,
  version, ms per tick, CPU and memory, uptime, world size, last backup); start, stop, restart, save,
  message everyone, time and weather; who is online (make operator, kick, ban), the whitelist, the
  operators and the bans; game rules as switches (keep inventory, PvP, mob griefing, day/night...); the
  world's backups (back up now, restore one with the world it replaces kept aside, delete) and a new
  world; a live console; and its settings (type, version, Modrinth mods or plugins, difficulty, mode,
  PvP, players, view distance, memory, MOTD, whitelist, operators, online mode, seed, backups kept).
  Needs `MINECRAFT_EULA="yes"`: Mojang's EULA is yours to accept.
- SSH from the app (`GATEWAY_SSH`, on by default): admins open a terminal on the server. The app is the
  SSH client and the gateway carries the connection to sshd here over a WebSocket, so sshd still checks
  the login (keys, `AllowUsers`, 2FA codes). Each device makes its own key and adds it with the password;
  the key is accepted only through the gateway (`from="127.0.0.1"`) and goes when the device is revoked.
  The app checks the server's host key against the fingerprints the gateway reports. Sessions are audited.
- `plugins` and `sf-plugins`: the plugins of every service that has them, in one place: Jellyfin
  (catalog, repositories, each plugin's settings), Navidrome (.ndp plugins, inspected first: author,
  permissions, SHA-256; settings and permissions), Nextcloud apps (and their settings), CrowdSec hub
  items, qBittorrent search plugins. Listed in the config (`NAVIDROME_PLUGINS` with each file's SHA-256,
  `QBIT_SEARCH_PLUGINS`, `CROWDSEC_HUB`; `JELLYFIN_PLUGINS` and `CLOUD_APPS` as before) or in your own
  files in `/etc/serverforge/plugins/` (`<service>/plugins.list`, `<service>/config/<id>.json`, applied on
  every run and backed up). Managed remotely from the app and the gateway API (`/api/v1/plugins`): what
  you install or set there is recorded in those files, so a rebuilt server gets it back. A run installs
  and configures; it never removes a plugin.
- Fixed: medialib's API kept serving the old code after an update (it restarted only when its
  systemd units changed); it now restarts when its code or settings change.
- Import a watchlist into the catalog: an IMDb or Letterboxd CSV export, a Trakt JSON export, or one
  title per line ("Title (Year)"), as wanted (handed over at the next sync) or known. `medialib import
  FILE [--known]`, `POST /api/import`, the dashboard and the app (My list > Import a list), MCP `media_import`.
  Nothing is listed twice.
- Dashboard and app: "Upcoming" in My list, the titles on your list that are not out yet, soonest first,
  with their release dates.
- The catalog sends a message when a title on the wanted list arrives ("Dune (2021) is in the library
  (asked by maria)"; several at once in one message), through the notify module's channels (ntfy,
  Telegram, e-mail). `MEDIALIB_NOTIFY="no"` turns it off.
- MCP: `plugins_list`, `plugins_inspect`, `plugins_preview` and `plugins_change`, with the same rule as
  dry_run/apply: a change needs the token of its own preview (same change, once, 30 minutes).
- `gateway`: one login for the serverforge app: a username, a password and a keyfile made for each
  device (Ed25519; the device signs a fresh challenge, so a stolen password alone, or a copied keyfile
  alone, gets nowhere). Behind it: status and alerts, the media catalog (requests record who asked),
  the web apps opened already signed in (the Authelia session is handed over), and server changes as
  plan, then your approval, then the run, refused if the config changed in between. `admin` and `family`
  accounts (`GATEWAY_USERS`), keyfiles per device (`GATEWAY_DEVICES`, or `sf-gateway device add`), which
  carry the fingerprint of the server's local certificate authority so the app trusts exactly this
  server. Revoke a lost phone with `sf-gateway device revoke USER DEVICE`. Everything is in an audit
  log (`sf-gateway audit`). Listens on 127.0.0.1 only; HTTPS through Caddy (`GATEWAY_DOMAIN`, or
  `gateway.<DNS_DOMAIN>` at home).
- Fixed: Audiobookshelf was left uninitialized (its root account went to whoever opened it first).
  medialink now creates it with a generated password (`ABS_USER`/`ABS_PASS` in
  `/etc/serverforge/media/credentials.env`, root-only) and adds the Audiobooks and Podcasts libraries.
  One set up by hand is left alone (the run asks for its login).
- Containers from the app (admins): a container's last log lines, and a restart (audited), through
  `/api/v1/containers/<name>/logs` and `/restart`; only containers that exist on the server.
- Change your own password in the app (`POST /api/v1/me/password`: the current one first, rate-limited; your
  other devices are signed out). The generated first password no longer has to be read on the server and kept.
- The app opens Audiobookshelf signed in too (`/api/v1/sessions/audiobookshelf`): its root account for
  admins, a user of their own (made on first use) for family accounts.
- The app opens Navidrome signed in too (`/api/v1/sessions/navidrome`): the server's Navidrome admin for
  admins, a Navidrome user of their own (made on first use, not an administrator) for family accounts.
- The app opens Jellyseerr signed in too (`/api/v1/sessions/seerr`): with the same Jellyfin account
  (the server's admin for admins, their own Jellyfin user for family accounts; Seerr makes the account
  on the first sign-in, allowed to request).
- Family accounts open Jellyfin signed in too, as a Jellyfin user of their own (same name, not an
  administrator), made on first use with a generated password kept root-only
  (`/var/lib/serverforge/gateway/jellyfin-users.json`). A Jellyfin user of that name made by hand is
  never taken over.
- The app opens Jellyfin signed in: the gateway's Jellyfin session also gives the server id the web
  client keys its sign-in on.

## 1.9.0: the media catalog (wanted, known, franchises, Seerr both ways), a new dashboard

### Changed
- The dashboard, redone for phones and desktops: four views (Overview, Media, Apps, System) with a
  sidebar on wide screens and a bottom tab bar on phones; live tiles with small graphs; problems first;
  app names as people say them; a light theme next to the dark one (follows the system); graphs sharp at
  any size. Media: posters in a grid, status chips, "My list" filtered by status, franchises as a
  checklist with a sticky "Get N" bar. Opened through a domain or tunnel, the other apps' links point at
  the server's home address (and say so) instead of links that cannot work.

### New
- The catalog (medialib): titles with a status (**have it**, **wanted**, **known**: recorded but not
  downloaded, **unavailable**), `know`, `want --entry`, `titles`.
  - **Film series** fill themselves in (the rest of each series you own, as known); `medialib related`
    shows a movie's prequels and sequels with what you have (a show: its seasons).
  - **Franchises**: `medialib franchise MCU` lists every film and show (TMDB collection, keyword or
    studio) in release order, marked have it / wanted / known; `--want missing` or a pick requests them.
  - **Jellyseerr both ways**: its requests come onto the list (with who asked); the movies and shows you
    want become Jellyseerr requests (albums still go to Lidarr).
  - Metadata from TMDB with `MEDIALIB_TMDB_KEY`, else Jellyseerr (no key needed), else the *arr apps.
  - Dashboard: a "Media" panel (find with posters, your library, the list, franchises with checkboxes);
    posters are fetched through the dashboard.
  - MCP: eight `media_*` tools for agents.
  - The catalog code moved to `medialib/catalog.py`.
- The wanted list (medialib, the other way round): `medialib want "Dune" --year 2021` (or a show, an
  album, or by id) and Radarr/Sonarr/Lidarr find and download it; it is ticked off when the file
  arrives. Only unambiguous matches are added (otherwise: the candidates). Also as a "Wanted" box on the
  dashboard, and `/api/wanted` on medialib's API (JSON only). Synced every 15 minutes.

### Changed
- Jellyseerr is now **Seerr** (`ghcr.io/seerr-team/seerr`, pinned), its maintained successor: the
  `fallenbagel/jellyseerr` image is deprecated and can no longer sign in to current Jellyfin. Same service
  name (`jellyseerr` in `MEDIA_SERVICES`), port and API; Seerr migrates an existing Jellyseerr by itself
  on first start (its folder is handed to its user, UID 1000). medialink speaks Seerr's setup API.

### Fixed
- 1.8.0 set `/etc/serverforge` to mode 0700 on every run (keeping the config copy): the dashboard could
  no longer read its config and stopped. The folder is 0755 again (its contents keep their own modes).
- `links`: with `EXPOSE_*`, containers could not reach the exposed app any more (e.g. Jellyseerr ->
  Jellyfin): Docker's own bridges now pass the per-link filter.
- `links`: a new `sf-links` did not take over until a reboot (the running service kept the old one in
  memory and put the old rules back); the service is restarted when it changes.
- The crowdsec test assumed no Docker on the machine (failed on the CI runner).

## 1.8.0: CrowdSec, --remove, --rebuild (disaster recovery), Cloudflare Tunnel, VM end-to-end tests

### New
- `cftunnel` module: Cloudflare Tunnel, apps reachable from the internet without opening a port (works
  behind CGNAT). cloudflared with the token kept root-only; what is published, under which name, stays
  your choice in Cloudflare, and the manual steps list each app's local address and when to add Access.
- `tests/vm/e2e.sh` and the `vm-e2e` workflow: every release is set up for real on a fresh Debian 12 VM
  (dry run, run, SSH on the new port, a second run with no drift, login screen, status, Docker).
- Disaster recovery: `setup.sh --rebuild REPOSITORY` on a new machine restores the old server's
  settings, generated passwords, restic settings, WireGuard and SSH host keys, registered app data
  and /home from its backups, and its config (disk-erasing switches off); then you dry-run and run.
  Every real run now keeps its config in `/etc/serverforge/config.env` for this. Tested on a VM: apps,
  backup, everything deleted, rebuilt, Forgejo back with its repositories and admin.
- `setup.sh --remove MODULE` (`-n` first, `--json` too): stops the module's services and containers,
  takes its Caddy site out and deletes the files it wrote (backed up first); data, generated secrets
  and packages stay. For the app-like modules; refused for the ones that hold the machine together or
  edit package settings. Removing crowdsec turns fail2ban back on.
- `crowdsec` module: CrowdSec from its own signed repository with the firewall bouncer, SSH read from
  the journal, `CROWDSEC_WHITELIST`, Docker's published ports guarded too (DOCKER-USER), its API moved
  off qBittorrent's port. Replacing fail2ban: take it out of MODULES and this module switches it off.
  Bans show in the daily digest and on the anvil screen.

## 1.7.1: qBittorrent follows the VPN's forwarded port; routed Jellyfin fixed

### New
- VPN port forwarding for qBittorrent: with `VPN_PORT_FORWARDING=on` in the tunnel's settings, gluetun
  sets qBittorrent's listening port to the forwarded one (on the VPN interface, no UPnP) whenever it
  changes, and resets it when the forward goes away, so a reconnect picks it up again.

### Fixed
- `media` (1.7.0): with Jellyfin routed through a VPN tunnel (`MEDIA_ROUTES="jellyfin=..."`) the module
  stopped while writing the compose file. The test now runs that case where errexit applies.

## 1.7.0: two-factor SSH, drift detection, Forgejo, dynamic DNS, Bazarr wiring

### New
- `ddns` module: dynamic DNS with DuckDNS or Cloudflare (record created, then updated in place). The
  address must agree between two services; a CGNAT address is refused with the reason; the token
  stays in a root-only file and never reaches a command line; a failure shows up in sf-health.
- The dashboard has a local name too: `https://dashboard.<DNS_DOMAIN>` with `LOCAL_HTTPS` (dns module). It
  is in the dashboard's allowed hosts, and Caddy proves itself with the dashboard's proxy secret.
- Wizard: two more media questions: Jellyfin for the TVs and phones at home (`JELLYFIN_BIND="lan"`), and
  torrents through a VPN (`MEDIA_ROUTES="qbittorrent=vpn"`, with where the provider's details go).
- `medialink`: Bazarr is wired up: connected to Sonarr and Radarr, and (the first time) a languages
  profile with `BAZARR_LANGUAGES` as the default for series and movies. Only the subtitle providers
  are left to you (most want an account of your own).
- The anvil logo in the dashboard header (and as its tab icon), and in fastfetch: a system-wide
  `/etc/xdg/fastfetch/config.jsonc` with the anvil (`anvil --logo`), unless one is already there.
- Dashboard: each VPN tunnel, up or down, and where it comes out (address, city, country), asked from
  inside the tunnel every 5 minutes by the Docker snapshot service. gluetun's control server stays
  unpublished; an auth file opens only its two read routes (it would close them after v3.40).
- `--status` shows each app's version and marks the ones whose newer image is already downloaded
  (`--json`: `image`, `version`, `update_ready` per container). Nothing is fetched to find out.
- `media`: with `JELLYFIN_BIND="lan"`, the Jellyfin apps at home find the server by themselves: a
  small host service answers their udp/7359 broadcast (Docker does not pass broadcasts to a container)
  with Jellyfin's id and the LAN address; the port is open to that LAN only. Jellyfin is also named
  after the server instead of its container id. `JELLYFIN_DISCOVERY="no"` leaves discovery out.
- The console login banner says "Anvil <distribution>" too, through getty drop-ins that show
  `/etc/anvil/issue`; `/etc/issue` (a base-files conffile) is never edited.
- `setup.sh --drift` (and `--drift --json`, the MCP tool `drift`): the managed files that were edited by
  hand or removed since serverforge wrote them. Real runs record each file's checksum; a module stops
  tracking files its config no longer asks for. sf-health alerts on drift (`NOTIFY_DRIFT`).
- `dockerui`: `DOCKERUI_ACCESS="readonly"` puts Portainer behind a Docker socket proxy that only answers
  reads (containers, logs, stats, images): a look-only UI that cannot stop, exec or pull, even with a
  leaked login. `full` (the default) is unchanged.
- `apps`: Forgejo (git hosting, SQLite): no installer page, sign-ups closed, an admin with a password
  Forgejo generates (kept root-only), git over SSH on the LAN address (`FORGEJO_SSH_PORT`, 2223).
- The anvil screen shows the VPN tunnels (up/down), the last backup and the open health problems.
- `backup`: a monthly restore test restores a random sample of files from the latest snapshot and
  compares them with the originals (sha256 for files unchanged since); a failure fails the unit, so
  sf-health tells you.
- `ssh2fa` module: two-factor SSH (key + TOTP code) in two steps, `enroll` then `yes`; refuses to enforce
  while a user has no secret; `no` restores PAM exactly. Verified on a VM with real logins.
- `MEDIA_IMAGE_<APP>` pins a media app to an image version; `sf-image-updates` (weekly, docker module)
  downloads newer images, restarts nothing and tells you which apps can be updated.
- JSON Schemas for the `--json` reports (`schema/`), checked against real output in the tests.
- `mcp/serverforge-mcp`: serverforge as an MCP server (list_modules, status, pending_steps, dry_run,
  apply). apply needs the token of a dry run of the same config contents and modules (once, 30 min).
- Dashboard: a "This server" panel with the GPU (and what it encodes), the named connections (up/down,
  address, which apps answer where) and the library catalog's numbers; the problems sf-health is
  tracking show in the alert bar, and a GPU reboot still pending is flagged.

### Fixed
- `dockerui` failed to create the admin on current Portainer (2.3x and later want a one-time setup
  token from the log). It now reads the token and sends it in a root-only header file.
- The dashboard's new panel reused a JavaScript name (caught by node in CI).
- The test mock saves its state before answering (an intermittent CI failure in the disk guard test).

## 1.6.0: single sign-on, storage pool, UPS, apps, --status

### New: apps
- `apps` module: Vaultwarden (sign-ups off, admin token root-only), Syncthing (sync ports LAN-only),
  Paperless-ngx (admin created on first start); local names via dns, Syncthing behind SSO.

### Tests
- The whole suite now passes as a normal user on any machine, not only as root in CI: tests no longer
  write to `/var/backups`, hand folders to uid 33, depend on this machine's sudo, or race the
  dashboard's first scan of a busy machine. Shellcheck 0.12 is clean too (pipes into `grep -q`).

### New
- `ups` module: NUT for a USB UPS, clean shutdown on low battery, every power event as a message; the
  unprivileged upsmon hands events to a root service through a spool. Verified with NUT's simulated UPS.
- `pool` module: mergerfs + SnapRAID: disks of any size as one folder, nightly parity sync that holds
  back (and tells you) after mass deletions, weekly scrub. Disks with data are never formatted.
  Verified on a VM: a "dead" disk's files restored from parity, checksums identical.
- `sso` module: one Authelia login in front of the browser-only admin pages at their local names
  (Caddy forward_auth), accounts with generated passwords, optional TOTP. Verified on the VM: redirect
  to the portal, login, the page behind it; Jellyfin left open for its apps.
- `dns`: names it made and no longer needs (an app removed, `DNS_DOMAIN` changed) are removed.
- `setup.sh --status` (and `--status --json`): one look at the server: system summary, open health
  problems, connections, containers and their health, pending manual steps.

## 1.5.0: hardware transcoding, alerts, library catalog, Navidrome, connections, home DNS, agents

### New: media extras
- Disk-space guard (`MEDIA_MIN_FREE_GB`): pauses qBittorrent and SABnzbd before the media disk fills
  up, resumes only what it paused once there is room, and tells you both times.
- qBittorrent speed limits, slow hours (`QBIT_SLOW_HOURS`) and seeding limits (ratio/days, then stop or
  remove), applied on every run.
- `unpackerr` (wired to the *arr apps by medialink) and `audiobookshelf` in `MEDIA_SERVICES`.

### New: home DNS
- `dns` module: AdGuard Home on the LAN (and VPN) address with ad blocking and encrypted upstreams,
  names for your apps (`jellyfin.home.arpa` ...), and `LOCAL_HTTPS` for HTTPS at home through
  Caddy's local certificate authority.

### New: the connection manager
- `links` module + `sf-links` service: named connections (`NET_LINKS="lan=wlan0 wan=eth0"`),
  `EXPOSE_<app>="lan wan"` per app (filtered per interface in DOCKER-USER, in place before Docker,
  swapped atomically), and return routing (a table per link, connection marks) so replies leave
  through the connection the request came in on. Follows DHCP changes; main table untouched.
- Tested on a VM with two network cards; the test found that restoring the mark on incoming requests
  sent them back out through the link's default route instead of into the container (fixed).

### New: Navidrome
- `navidrome` in `MEDIA_SERVICES`: music for Subsonic apps, music folder read-only, running as the
  media user; `NAVIDROME_BIND` / `NAVIDROME_DOMAIN`. `medialink` creates the admin and connects
  Lidarr (Subsonic) so imports show up at once. The wizard adds it with Lidarr.
- Tests now cover Lidarr in `medialink` (root folder, download clients, Prowlarr, login).

### New: a catalog of your library
- `medialib` module: every movie, episode and track in a SQLite catalog, independent of Jellyfin and
  Navidrome: titles, ids, resolution, codecs, HDR, audio/subtitle languages. Updated on every
  import/upgrade/rename/delete through a Custom Script connection in Sonarr/Radarr/Lidarr (added by
  medialink) and an inbox watched by systemd; an hourly incremental scan for files added by hand.
  CLI (`search`, `stats`, `missing-subs`, `show`, `export --csv`) and a read-only JSON API.

### New: alerts
- `notify` module: alerts through ntfy, Telegram or e-mail (`sf-notify`); msmtp as the system's
  sendmail so cron/unattended-upgrades/smartd mail arrives; `sf-health` every 15 minutes (failed
  services, full disks, degraded RAID, SMART, backups, VPN tunnels, pending reboot), each problem
  reported once and once more when resolved; a daily digest; a test message when channels change.

### New: hardware transcoding on Intel (Iris Xe, UHD, Arc) and AMD GPUs
- `gpu` module: finds the GPU, installs its VA-API driver (Intel iHD, non-free build when available;
  Mesa for AMD), firmware and tools, turns on GuC/HuC on Intel Gen9-11 when needed (one reboot),
  checks it with `vainfo` and records its codecs in `/etc/serverforge/gpu/gpu.json`.
- `medialink`: Jellyfin uses Intel QuickSync / VA-API with exactly the codecs the GPU handles,
  including HEVC/AV1 encoding and low-power encoders where possible.
- `photos`: Immich transcodes on the GPU. The anvil screen shows the GPU. The wizard adds `gpu` when
  the machine has one and video apps are chosen.

### Project
- Licensed under the GNU AGPL-3.0-or-later with an attribution term (LICENSE, NOTICE); CONTRIBUTING.md,
  SECURITY.md (private vulnerability reports), issue and PR templates. TODO.md lists what comes next.

### New: watch at home, and VPN tunnels per app
- `media`: `JELLYFIN_BIND="lan"` publishes Jellyfin on the LAN address as well (TVs and phones at home);
  `JELLYFIN_DOMAIN` publishes it over HTTPS through Caddy.
- `media`: `MEDIA_ROUTES="qbittorrent=proton"` routes apps through named VPN tunnels (pinned gluetun:
  ProtonVPN, Mullvad, ... or your own WireGuard server), with a kill switch. A route to an unconfigured
  tunnel stops the module and writes a commented template instead of starting the app unprotected.
- Tested on a Debian 12 VM: traffic through the tunnel, no connection while the VPN server is down,
  Sonarr still reaches qBittorrent, Jellyfin on the LAN address.

### Fixed (found on the VM)
- `medialink`: could not read qBittorrent's temporary password (it asked for a container named
  `qbittorrent`; compose names it `media-qbittorrent-1`); the SABnzbd restart had the same bug.
- `medialink`: qBittorrent 5 answers a successful login with an empty 204, which was taken for a
  failure; fresh installs with the current image could not be configured.

### New: run it with an AI agent
- `--json`: one machine-readable JSON document on stdout, the log on stderr. Runs report the plan,
  each module's status, the changes a dry run would make, the end of a failed module's output, the
  manual steps, `reboot_required` and the exit code; early errors answer in JSON too. `--list`,
  `--steps` and `--version` take it as well; `--list --json` gives each module's settings and
  defaults. With `--json` a run needs `-n` or `-y`, so it never waits on a prompt.
- `AGENTS.md`: how an agent operates serverforge for a user (dry run first, the user's go, hard stops
  for RAID, SSH, published services and reboots, secrets) and how it changes the code. `CLAUDE.md`
  loads it for Claude Code, and the `serverforge` Claude Code skill (`.claude/skills/`) applies it.

## 1.4.1: a real anvil

### Changed
- `anvil`: a new logo, drawn as a vector (`anvil/art/anvil.svg`) and traced into plain ASCII by
  `anvil/art/svg2ascii.py` (outline + glyph shape matching). Pure ASCII, so it looks the same in
  every terminal and locale; the test suite checks it still matches the drawing.

### Fixed (found on a real Debian 12 VM)
- `anvil`: an enabled ufw showed as "firewall off" (ufw.service is only active after a reboot).
- `anvil`: "ssh hardened" looked for the wrong sshd drop-in.
- anvil zsh theme: the git branch never showed (oh-my-zsh computes `git_prompt_info` in the
  background only when it appears literally in `PROMPT`).

## 1.4.0: Anvil

### New
- `anvil` module, part of the baseline: a server serverforge sets up and hardens becomes an
  **Anvil** system.
  - The OS is named "Anvil <distribution>" in `/etc/os-release` (Debian becomes Anvil Debian, Ubuntu
    becomes Anvil Ubuntu). Only `NAME`/`PRETTY_NAME` change; `ID`, versions and codenames stay, so
    package managers and Docker's repositories keep working. An apt hook and a systemd path unit
    rename it again after upgrades; `anvil-os restore` or `ANVIL_OS_NAME=no` undoes it.
  - `anvil`: an anvil logo with a system summary and your support contact (`ANVIL_SUPPORT`), shown
    at every login; `anvil --plain` prints a report to paste into a support request.
  - zsh + oh-my-zsh with the new `anvil` theme for the admin (`ANVIL_ZSH_USERS`), made their login
    shell. One shared root-owned oh-my-zsh copy; an existing `~/.zshrc` is never rewritten.
- The dashboard shows the Anvil name (it reads `PRETTY_NAME`).

## 1.3.0: interactive setup

### New
- `sudo ./setup.sh --wizard` (also `-w`, `-i`, `--interactive`) builds the config with you.
  - It asks role by role, with defaults detected from the machine, checks every answer, and adds
    what the roles need (Docker, Caddy, the media server).
  - It saves the config root-only, backing up the previous one, then offers a dry run and the real run.
  - Run it on an existing file to change it: your values are the defaults, and settings it does not
    ask about are kept.
  - No passwords are asked: the modules generate them, as before.
- `sudo ./setup.sh` with no config on a terminal offers the wizard instead of running the baseline.

## 1.2.0: live TV channels

### New
- `iptv`: virtual "cable TV" channels from your Jellyfin library, watched in Jellyfin Live TV
  (guide and channels, tuning in mid-programme).
  - Tunarr by default; `IPTV_ENGINE=ersatztv` switches to ErsatzTV (pinned to v26.11.3).
  - Runs on the media stack's network, so the engine and Jellyfin find each other by name.
  - Media read-only at the same `/data` path as Jellyfin, GPU passthrough when there is one, a
    filler folder for bumpers and idents, localhost-only by default (the UI has no login).
  - Switching engines removes the old container but keeps its channels on disk, with a warning.
  - The manual steps give the exact Jellyfin source, tuner and guide URLs for the chosen engine.
- The dashboard recognises Tunarr and ErsatzTV.

## 1.1.0: your own Google / Microsoft suite, plus a full review

### New: drive, office, calendar and photos
- `cloud`: Nextcloud (files and sync, sharing, calendar, contacts, tasks, notes, deck, forms) with
  Collabora Online for documents, on PostgreSQL + Valkey with a background-jobs container.
  - Installed and configured through `occ`: apps, trusted domains, proxy settings, cron jobs, and
    family accounts (`CLOUD_USERS`) with generated first passwords.
  - Collabora is wired to Nextcloud on their private network and shares Nextcloud's domain, so no
    second certificate is needed.
- `photos`: Immich (phone backup, timeline, albums, sharing, faces, smart search), based on its
  own release compose file.
  - The admin and family accounts are created through its API, and the share-link address and
    machine learning are set in its config.
- Both can run three ways: HTTPS through Caddy (`*_DOMAIN`), LAN-only (`*_BIND=lan`), or localhost
  with an SSH tunnel. They are never published on all addresses.
- Their secrets are Docker secrets or a 0600 `.env`, never on a command line.
- Backup registry: modules declare extra paths, excludes and pre-backup steps in
  `/etc/serverforge/backup.d`. Nextcloud gets a `pg_dump` before every backup; live database files
  and rebuildable thumbnails are excluded.
- Live manual steps for every device: desktop and phone apps, CalDAV/CardDAV, the Immich app, and
  importing from Google Takeout.

### Fixed (could break a server or hide a failure)
- **Module failures were silently ignored.** Modules ran inside `if ( … )`, which disables `set -e`,
  so a failing command was skipped and the module still reported "done" (for example a failed
  `mdadm --create` carried on to mkfs and fstab). Modules now run with errexit really in force;
  the first failing command stops the module and is reported with its file, line and command.
- **SSH port changes could lock you out.**
  - On Ubuntu 22.10+ sshd is started by `ssh.socket`, so a new `SSH_PORT` never took effect while
    the firewall only allowed the new port. The socket is now rebuilt.
  - The new port is opened in ufw/firewalld (and SELinux on RHEL) before sshd moves.
  - The run fails loudly if nothing listens on the new port afterwards.
- **Root access could be lost.** With `-y` the admin user had a key but no password, so it could
  log in but not use sudo, while root login was switched off. Root login and `AllowUsers` are now
  only restricted once an allowed user can log in and use sudo (checked with `sudo -l`).
- A config rejected by `sshd -t` is now replaced by the previous one, instead of the file being
  deleted, which dropped all hardening.
- **More SSH lockout paths, found in an independent review:**
  - A new port already held by another program (a container, say) is refused before anything changes.
  - The new port is checked for a real SSH banner, not just for "something listens".
  - When sshd does not answer, the old config is put back and re-applied.
  - The firewall keeps every port sshd really uses open, not just `SSH_PORT`.
  - Root no longer counts as a way in when `SSH_PERMIT_ROOT=no` switches root login off.
- **Docker:** merged log options are only added for the local/json-file log drivers (journald would
  have refused them and stopped every container), live-restore is left out on swarm nodes, and the
  merged `daemon.json` is checked with `dockerd --validate` before docker is restarted.
- **RAID:** no longer aborts on a btrfs-subvolume or ZFS root.
- **Backups:** a re-run never creates a repository that already existed, for example when the backup
  disk is unplugged. Only a repository never seen working may be created, and never inside an fstab
  mount point that is not mounted.

### Security
- **WireGuard QR codes were written to the log.** The codes contain the client's private key, and
  `/var/log/serverforge.log` was world-readable. The QR now goes to the terminal only, and the log
  is root-only (0600).
- The Tailscale auth key is no longer passed on the command line; it goes through a 0600 file.
- The *arr login probe no longer puts the API key on curl's command line.
- **restic:** the password was written unquoted into a file that is sourced as shell code (so it
  could break, or run). It now lives in `/etc/restic/password` (`RESTIC_PASSWORD_FILE`), and
  older installs are migrated.
- **Dashboard:**
  - The web app no longer gets the Docker socket, which made it root-equivalent. A separate,
    sandboxed root service writes a container snapshot file instead.
  - `X-Forwarded-For` is only trusted on requests that carry a secret header added by its own Caddy
    site, so a spoofed header (from the internet, an SSH tunnel or a local user) no longer bypasses
    the login rate limit.
  - At most 64 connections are held open at once.
  - Login attempts are counted before they are checked, so parallel guesses can't slip past the
    limit, and at most two password hashes run at once (no CPU exhaustion).
  - A Host allow-list blocks DNS rebinding when it listens on localhost.
  - Connections time out after 30 s (no slowloris).
  - The systemd unit has a syscall filter and more sandboxing.
- Samba now refuses everyone except localhost, the LAN and the VPN (`hosts deny = ALL`), so it is
  safe even when no firewall is active. IPv6 on the LAN (link-local and the LAN's prefixes) is
  allowed too: Windows often tries it first, and a refusal there is an error, not a fallback.
- Passwords are detected from the shadow file instead of `passwd -S`, whose output differs on RHEL
  ("PS" vs "P"). On RHEL that had re-applied `ADMIN_PASSWORD_HASH` on every run.

### Your data and settings are respected
- `media` no longer runs `chown -R` over the whole library and appdata on every run: it only sets
  ownership on folders it creates.
- `docker` merges its defaults into an existing `daemon.json` instead of overwriting it, so
  registry mirrors, GPU runtimes and your own log settings stay.
- `nas` keeps your own shares in `/etc/samba/smb.local.conf`, which is never overwritten. Share
  folders are no longer re-owned on every run.
- Changing `RESTIC_PASSWORD` for an existing repository is refused with a warning. Changing it
  would have locked you out of your own backups.
- The backup script never creates a repository. An unmounted backup disk now makes the backup fail
  instead of silently starting a new repository on the system disk.
- New config files are validated before they replace the old ones (Caddyfile, `smb.conf`, sudoers),
  so a bad change no longer leaves a broken file in place.
- `ADMIN_PASSWORDLESS_SUDO=no` now removes the NOPASSWD rule again. It is kept if the user has no
  password, so sudo keeps working. Sudoers file names with a dot (which sudo ignores) are sanitised.

### Robustness
- apt waits for the dpkg lock (fresh VMs are often still updating), never stops at a config-file
  prompt, and never asks about service restarts.
- `fail2ban` installs `python3-systemd`, which its journal backend needs and which apt only pulls
  in as a recommendation.
- Reverse-path filtering is loose instead of strict, which broke VPN exit nodes, subnet routers and
  multi-homed hosts.
- **RAID:**
  - `mdadm.conf` is matched by array UUID; the old match could match nothing and skip it.
  - fstab is guarded against an empty UUID and against a mount point that is already taken.
  - fsck pass is 0 for xfs and btrfs.
  - systemd is reloaded after fstab changes.
- **WireGuard:**
  - `iptables` is installed (wg-quick needs it).
  - Behind NAT, clients get the public address as their endpoint.
  - Clients route the home LAN by default (`WG_ALLOWED_IPS` to change).
  - firewalld support.
- **Docker** on Mint, Pop!_OS and other derivatives uses the parent distribution's codename; Kali
  uses the current Debian stable (`DOCKER_APT_CODENAME` overrides it).
- **base:**
  - The hostname is validated.
  - On rename, the old name on the `127.0.1.1` line is replaced in place, so a
    `host.example.com host` entry keeps its domain.
  - cloud-init is told to keep the new name across reboots.
  - Locales work on both Debian and Ubuntu.
  - Debian minimal gets `sudo`.
- **Swapfile:** creation is skipped on btrfs, and a failure no longer aborts the module.
- **Dashboard:**
  - Port probes run in their own thread, so the live view never freezes.
  - Server IPs show again (the sandbox blocked netlink).
  - Routine polling is no longer written to the journal.
  - Background tabs stop polling.
  - IPv6 bind addresses work.

### New
- Modules always run in dependency order, duplicates are ignored, and the end of the run prints a
  per-module summary with timings.
- `--list` shows descriptions, and `--version` prints the version.
- A lock prevents two runs at once, and a warning appears for a world-readable `config.env`.
- New options:
  - `FW_ALLOW_FROM_LAN=auto`
  - `ADMIN_PASSWORD_HASH`, for unattended sudo passwords
  - `WG_ALLOWED_IPS`, `WG_CLIENT_DNS`
  - `DASH_ALLOWED_HOSTS`
  - `/etc/restic/env.local` for cloud credentials; an old-format env file's extra lines move there
  - `DOCKER_APT_CODENAME`
- The NAS allows the VPN subnet (WireGuard or Tailscale), in Samba and in the firewall.
- Manual steps:
  - When the server is behind a router, they give the public address for DNS and say which ports
    to forward.
  - They say how to close the old SSH port, and when root login was left on on purpose.
- Tests:
  - `tests/run_all.sh` runs lint and all tests.
  - New tests for the runner, the SSH lockout guards (port conflicts, rollback, root handling),
    WireGuard clients, backups (with real restic: registry, migration, no silent re-init), the cloud
    and photos modules, plus more dashboard security tests.
  - Where they are installed, the real `docker compose` and `caddy` check the generated compose
    files and Caddy sites.
  - A GitHub Actions workflow runs it all.
