# serverforge

A modular, idempotent Linux server setup script. Debian/Ubuntu first, with best-effort
support for RHEL-family distros. Safe to re-run: every step checks state before changing
anything, changed config files are backed up to `/var/backups/serverforge`, and config files
that have a validator (sshd, Caddy, Samba, sudoers) are checked before they replace anything.

## Quick start

Get it (a signed release: the installer checks the signature and the checksum before it unpacks anything,
into `/opt/serverforge`; it changes nothing else):

```bash
curl -fsSL https://raw.githubusercontent.com/BadSiliconLabs/serverforge/main/install.sh | sudo bash
cd /opt/serverforge
```

Or `git clone` it. The easy way to set it up: answer a few questions, and serverforge writes the config, shows a dry run and runs it.

```bash
sudo ./setup.sh --wizard
```

By hand:

```bash
./setup.sh --template list                                   # ready configs: minimal, docker-host, home-media, family-cloud, media-tv
./setup.sh --template home-media > config.env && chmod 600 config.env   # edit it (or start from config.example.env: every option)
sudo ./setup.sh -c config.env -n      # dry run: shows exactly what would happen
sudo ./setup.sh -c config.env         # do it
```

How the server is doing, any time (system, health problems, connections, containers, pending steps):

```bash
sudo ./setup.sh --status          # or --status --json
sudo ./setup.sh --drift           # files serverforge manages that someone edited by hand (exit 1 if any)
```

Taking a module out again (its services, containers, Caddy site and the files it wrote; your data,
the generated passwords and the packages stay). Look first, then take it out of `MODULES` too:

```bash
sudo ./setup.sh --remove photos -n    # what would happen
sudo ./setup.sh --remove photos -y
```

It works for the app-like modules (media, medialink, medialib, iptv, cloud, photos, apps, dashboard,
dns, sso, dockerui, ddns, notify, backup, crowdsec) and refuses the ones that hold the machine together
or edit package settings (ssh, firewall, users, disks, Samba, Caddy, Docker ...).

One-off module runs without a config file:

```bash
sudo ./setup.sh -m base,docker,caddy -y
sudo ./setup.sh --list
```

## Interactive setup (`--wizard`)

`sudo ./setup.sh --wizard` builds `config.env` with you, then runs it:

1. **This server and you**: host name, time zone and locale (detected), admin user, SSH key
   (paste one, use your GitHub keys, or keep the installed ones), SSH port, LAN trust, auto-reboot.
2. **What it should do**: pick roles from a numbered list (Docker, Portainer, Caddy, media
   server, live TV, NAS, VPN, cloud drive + office, photos, dashboard, backups, RAID). The
   security baseline is always included, and what a role needs is added by itself (Docker for
   the apps, Caddy for a domain, the media server for live TV).
3. **A few questions per role**: folders, which media apps, family accounts, and for each web
   app how you will reach it: HTTPS with your domain, your home network, or only through an
   SSH tunnel/VPN.
4. **Review and save**: it shows the whole file, saves it root-only (0600), and keeps a dated
   copy of the previous one.
5. **Run**: a dry run first (recommended), then the real run, or stop and run it later.

Details:
- Every answer is checked; a wrong one is explained and asked again.
- No passwords are asked: each module generates its own and keeps it root-only.
- Run it again on an existing file (`--wizard -c FILE`) to change it: your current values are
  the defaults, so Enter keeps them, and settings it does not ask about are kept as they are.
- RAID is only armed after you type `ERASE` for the disks you picked.
- Running `sudo ./setup.sh` with no config on a terminal offers the wizard.
- Answers can be piped in (one per line), which is how `tests/test_wizard.sh` drives it.

## Modules

| Module     | What it does |
|------------|--------------|
| `base`     | hostname, timezone, NTP, locale, essential tools, persistent journal, shell defaults |
| `user`     | admin user with sudo and your SSH key (each key checked with `ssh-keygen` before install) |
| `ssh`      | hardened sshd drop-in, validated with `sshd -t`; lockout guards, see below |
| `ssh2fa`   | two-factor SSH: your key AND a code from an authenticator app, switched on in two safe steps (enroll, then yes) |
| `firewall` | ufw (Debian) or firewalld (RHEL); default deny in, SSH allowed first |
| `links`    | the connection manager: name your network connections, choose which apps answer on which, replies leave the way they came in, see below |
| `fail2ban` | SSH brute-force protection using the systemd journal and your firewall backend |
| `updates`  | upgrades now + unattended security updates, optional auto-reboot |
| `sysctl`   | network/kernel hardening, BBR, inotify limits, 1G swapfile on small hosts with no swap |
| `anvil`    | the Anvil identity: the OS becomes "Anvil Debian" / "Anvil Ubuntu", an anvil logo + system screen at login, zsh with the anvil theme, see below |
| `pool`     | disks of any size as one folder (mergerfs) with SnapRAID parity, nightly sync that stops after mass deletions, see below |
| `ups`      | a UPS on USB (NUT): clean shutdown when the battery runs low, messages when the power goes and comes back |
| `gpu`      | hardware video transcoding: Intel (Iris Xe, UHD, Arc) or AMD GPU, drivers and firmware, checked with `vainfo`; Jellyfin, live TV and Immich then use it, see below |
| `notify`   | alerts on your phone or by e-mail (ntfy, Telegram, SMTP), system mail delivered, health checks every 15 minutes, see below |
| `crowdsec` | CrowdSec instead of (or next to) fail2ban: SSH attacks banned, plus the community blocklist; guards Docker's ports too |
| `cftunnel` | Cloudflare Tunnel: apps reachable from the internet without opening a port (works behind CGNAT); you choose what in Cloudflare, or with `CFTUNNEL_HOSTS` (serverforge sets the hostnames and DNS records through Cloudflare's API) |
| `plugins`  | the services' plugins in one place (Jellyfin, Navidrome, Nextcloud apps, CrowdSec hub, qBittorrent search): from the config, your files, or the app, with each plugin's settings |
| `gateway`  | one login for the serverforge app: username + password + a keyfile per device; status, media, the web apps signed in, approved server changes |
| `ddns`     | dynamic DNS: a DuckDNS or Cloudflare name that follows your home's public address (every 5 minutes; CGNAT detected) |
| `raid`     | mdadm array + filesystem + fstab + initramfs. **Destructive**, see below |
| `docker`   | Docker Engine + compose from the official repo, log rotation (your own `daemon.json` settings are kept), admin in `docker` group |
| `dockerui` | Portainer CE web UI for Docker (localhost-only); the admin account is created for you |
| `vpn`      | WireGuard server plus ready-made client configs and QR codes, or Tailscale |
| `nas`      | Samba shares (optional NFS), reachable from your LAN and VPN only; your own shares go in `/etc/samba/smb.local.conf` |
| `caddy`    | Caddy reverse proxy with automatic HTTPS (starter Caddyfile, never overwrites your edits) |
| `medialib` | a catalog of every movie, episode and track (SQLite), independent of Jellyfin, updated on every download, see below |
| `media`    | compose stack: Jellyfin, Sonarr, Radarr, Prowlarr, qBittorrent, SABnzbd (+ Lidarr, Navidrome, Bazarr, Jellyseerr, FlareSolverr); Jellyfin/Navidrome on the LAN, VPN tunnels per app |
| `medialink`| wires that stack together through the apps' APIs and collects your indexer/usenet details, see below |
| `iptv`     | "cable TV" channels from your library (Tunarr, or ErsatzTV) in Jellyfin Live TV, see below |
| `cloud`    | your own Google Drive / Microsoft 365: Nextcloud (files, sync, calendar, contacts, tasks, notes) + Collabora office, see below |
| `photos`   | your own Google Photos: Immich (phone backup, timeline, albums, sharing, faces, search), see below |
| `apps`     | Vaultwarden (passwords), Syncthing (file sync), Paperless-ngx (documents), Forgejo (git), Uptime Kuma (is everything up, with alerts): `APPS="vaultwarden syncthing paperless forgejo uptime"` |
| `dashboard`| **optional**, password-protected home page: every service/port on the box, status, disks, live btop-style view, the GPU and how busy it is, connections, library numbers and open health problems |
| `sso`      | one login (Authelia) in front of the admin pages at home: the *arr apps, qBittorrent, AdGuard, Portainer, see below |
| `dns`      | DNS for your home network with ad blocking (AdGuard Home), names like `jellyfin.home.arpa` for your apps, optional HTTPS at home, see below |
| `backup`   | restic with systemd timer, retention policy, weekly data verification, a monthly restore test |

**Order.** Modules always run in the order of this table, whatever order you list them in
(storage before what writes to it, Docker before containers, VPN before the NAS so shares can
allow the VPN subnet, Caddy before the dashboard). Duplicates are ignored.

**Failures.** Each module runs in its own subshell with `set -e` really in force: the first
failing command stops that module, is reported with its file and line, and the module is marked
FAILED in the summary. The other modules still run; the run exits non-zero.

## Safety rails worth knowing

- **SSH lockout protection.** Every run checks the real machine:
  - password logins stay on until an allowed user has a key in `authorized_keys`;
  - root login and `AllowUsers` are only restricted once an allowed user can log in **and** use
    sudo (a password, or passwordless sudo). Otherwise they are left as they are and the
    manual steps say what is missing;
  - a new `SSH_PORT` is opened in ufw/firewalld (and SELinux on RHEL) before sshd moves to it,
    Ubuntu's socket-activated sshd (22.10+) is handled, and the module fails loudly if nothing
    listens on the new port afterwards;
  - a config `sshd -t` rejects is replaced by the previous one, exactly.

  Always test a second SSH session before closing the first.
- **Two-factor SSH in two steps.** `SSH_2FA="enroll"` makes each allowed user's secret and shows the
  QR code on demand (`sudo sf-2fa-qr <user>`), enforcing nothing; `SSH_2FA="yes"` then asks for the key
  and the code, and refuses while any allowed user has no secret. Tested on a VM: key alone refused,
  wrong code refused, right code accepted once, and everything restored with `SSH_2FA="no"`.
- **RAID refuses by default.** It needs `RAID_I_UNDERSTAND_DATA_LOSS=yes`, an interactive
  confirmation (unless `-y`), and it refuses mounted disks, the root disk, and wrong device
  counts for the chosen level. Existing signatures are printed first.
- **Docker bypasses ufw.** Published container ports go straight to iptables. Everything
  serverforge starts binds to `127.0.0.1`; put Caddy or a VPN in front. Do the same for your own containers.
- **Secrets.** `config.env` can contain passwords and keys: keep it `chmod 600` (setup.sh warns if
  it is not). Generated credentials live in root-only files under `/etc/serverforge`, the restic
  password in `/etc/restic/password`. Secrets never go on a command line (visible in `ps`) or in
  the log; `/var/log/serverforge.log` is root-only. WireGuard QR codes are shown on the terminal only.
- **A config you can keep in git**: encrypt it with [age](https://age-encryption.org) and run it as it is:
  `age-keygen -o /root/.config/serverforge/age-identity.txt`, then
  `age -R recipients.txt -o config.env.age config.env` (recipients: your key, and root's on the server),
  then `sudo ./setup.sh -c config.env.age -n`. It is decrypted in memory (`/dev/shm`, 0600) for the run
  only and removed after; `SF_AGE_IDENTITY` points at another key. The copy serverforge keeps for the app
  and `--rebuild` (`/etc/serverforge/config.env`) stays root-only.
- **Your edits survive.** Files you are expected to change are never rewritten: an unmanaged
  Caddyfile, `daemon.json` keys you set, `smb.local.conf`, `/etc/restic/env.local`, existing
  media folders (never re-owned).
- **Dry run first.** `-n` prints every command and file write without touching the system.
- **One run at a time.** A lock stops two runs from editing the same files at once.

## Anvil: the name, the login screen and the shell (`anvil`)

A server serverforge has set up and hardened is an **Anvil** system: Debian becomes **Anvil Debian**,
Ubuntu becomes **Anvil Ubuntu**, Rocky becomes **Anvil Rocky Linux**, and its logo is an anvil.
`anvil` is part of the baseline (`-a`, the wizard and the default `MODULES`).

- **The OS name.** `NAME` and `PRETTY_NAME` in `/etc/os-release` get "Anvil " in front, so
  `hostnamectl`, the dashboard, fastfetch and friends show `Anvil Debian GNU/Linux 12 (bookworm)`.
  `ID`, `ID_LIKE`, the version and the codenames are left exactly as the distribution ships them:
  apt, dnf, Docker's repositories and release upgrades pick packages by those, and keep working.
  The original names are kept as `ANVIL_BASE_NAME` / `ANVIL_BASE_PRETTY_NAME`.
  The distribution's own file (`/usr/lib/os-release`) is never edited. When a package upgrade puts it
  back, an apt hook (Debian family) and a systemd path unit (everywhere) name it Anvil again, with the
  new version. `sudo anvil-os status`, `sudo anvil-os restore`, or `ANVIL_OS_NAME="no"` to undo it.
  The console login banner says the Anvil name too, without touching `/etc/issue` (a package config
  file: editing it would mean a question at the next release upgrade). The getty units get a drop-in
  that shows `/etc/anvil/issue`, whose name comes from os-release; it is rebuilt from the
  distribution's own unit after package upgrades, and removed by `anvil-os restore`. Open consoles
  are not restarted: the new banner shows at the next login prompt.
- **fastfetch.** Where fastfetch is installed, it shows the anvil too (a system-wide
  `/etc/xdg/fastfetch/config.jsonc`, written only if there is none of someone else's; your own
  `~/.config/fastfetch/config.jsonc` still wins).
- **The screen.** `anvil` prints an anvil logo next to the essentials: OS and the distribution it
  is based on, serverforge version and last run, kernel, machine, uptime, load, CPU, memory, disk,
  address, firewall/fail2ban/SSH state, running containers, anything that needs attention (a reboot,
  failed services) and your support contact (`ANVIL_SUPPORT`). It is shown at every login (through
  the login message on Debian/Ubuntu, so it works whatever the shell). `anvil --plain` prints the
  same as plain text, ready to paste into a support request. It never goes on the network and needs
  no root.
- **The shell.** zsh with oh-my-zsh and the `anvil` theme: a two-line prompt in forge orange and
  steel grey, the git branch with a dirty marker, the exit code of a failed command, the time, and
  a red user name in a root shell. No special font needed. One shared, root-owned oh-my-zsh copy in
  `/opt/oh-my-zsh` is updated from GitHub on every run (its own auto-update is off, so users cannot
  change what every shell runs). The settings live in `/usr/local/share/anvil/zshrc`, which
  serverforge keeps up to date; each user's `~/.zshrc` just loads it, and **an existing `~/.zshrc` is
  never rewritten** (the manual steps give the line to add). `ANVIL_ZSH_USERS` (default: the admin)
  get zsh as their login shell unless `ANVIL_ZSH_DEFAULT_SHELL="no"`. If GitHub cannot be reached,
  zsh still gets the anvil prompt, without the oh-my-zsh plugins.

The logo is drawn as a vector, `anvil/art/anvil.svg` (to the 40-column character grid, so its
straight edges land on whole cells), and traced into ASCII by `anvil/art/svg2ascii.py`: it renders
the drawing, takes its outline, and gives every character cell the glyph (`_ / \ | ( ) ' . ,` ...)
whose actual shape best matches the outline there. To change the logo, edit the drawing and run
`python3 anvil/art/svg2ascii.py anvil/art/anvil.svg --cols 40 --thick 1 --bash` (needs cairosvg,
numpy and Pillow), then paste the result into `anvil/anvil`; `tests/test_anvil.sh` checks they match.

```
                                        admin@nas01
                                        -----------
              _______________________   OS         Anvil Debian GNU/Linux 12 (bookworm)
     __.-/'``` _____________________|   Based on   Debian GNU/Linux 12 (bookworm)
__-/``                            __|   Forged by  serverforge 1.11.1, last run 2026-12-27 09:10
  ````''\--.,_                ,/'``     Kernel     6.1.0-28-amd64
              `\_           _'          Uptime     3d 4h 12m
                |           |           Load       0.12 0.30 0.25  (4 cores)
               _'           '_          Memory     1.9G / 7.7G (24%)
           _./'               `\._      Disk /     12G / 98G (13%)
          |_______,-/'''\-,_______|     Address    192.168.1.20
                                        Security   firewall on · fail2ban on · ssh hardened
                                        Containers 9 running
                                        Support    help@example.com
```

## When the server dies: rebuilding from the backups (`--rebuild`)

Every real run keeps the config it used in `/etc/serverforge/config.env`, so it is in the backups
(`backup` module) with everything else. On a new machine:

```bash
git clone https://github.com/BadSiliconLabs/serverforge && cd serverforge
sudo RESTIC_PASSWORD_FILE=/root/restic-pw ./setup.sh --rebuild sftp:backup@nas:/restic   # the password you saved
sudo ./setup.sh -c config.env -n     # look
sudo ./setup.sh -c config.env -y     # the apps start on their restored data
```

`--rebuild` restores serverforge's settings and generated passwords, the restic settings (backups go
on to the same place), the WireGuard keys (phones keep working), the SSH host keys (no "host key
changed" for anyone), every app data path the modules registered for backup, and `/home`. Not the
rest of `/etc`: fstab, machine-id and the network belong to the new machine. The config comes back
with `RAID_I_UNDERSTAND_DATA_LOSS` and `POOL_FORMAT` set to "no": disk names differ on new hardware,
so check them first. Nothing starts until you run it. `SNAPSHOT=<id>` picks an older snapshot.

## Home DNS, ad blocking and HTTPS at home (`dns`)

- **AdGuard Home** answers DNS on this server's LAN address (and the WireGuard address when the VPN
  runs), never on every interface. Point your router's DHCP DNS setting at the server and every
  device at home gets ad and tracker blocking; upstream queries leave encrypted (DNS-over-HTTPS,
  `DNS_UPSTREAMS`). The admin is created through AdGuard's first-run API with a generated password.
- **Names for your apps**: `jellyfin.home.arpa`, `photos.home.arpa`, `sonarr.home.arpa`... for the
  apps this config runs (`DNS_DOMAIN`, default the domain reserved for home networks). Your own
  rewrites in AdGuard are kept; ours follow the server if its address changes.
- **HTTPS at home** (`LOCAL_HTTPS="yes"`, with the `caddy` module): `https://jellyfin.home.arpa` with a
  certificate from Caddy's own local authority. Install its root certificate on each device once
  (it is offered at `http://ca.home.arpa/`); no public domain or port forwarding needed.

### One login for the admin pages (`sso`)

With `dns` and `LOCAL_HTTPS`, add `sso`: the browser-only admin pages (the *arr apps, qBittorrent,
SABnzbd, AdGuard, Portainer; `SSO_PROTECT` to choose) ask for one Authelia login at
`https://auth.<domain>` first, so they can be opened from any device at home without SSH tunnels.
Jellyfin, Navidrome, Immich, Audiobookshelf and Jellyseerr stay outside: their phone and TV apps could
not get past a login page. `SSO_USERS="alice bob"` (passwords generated by Authelia itself and kept
root-only), `SSO_2FA="yes"` for a TOTP second factor. Browsers refuse a shared login cookie for
`home.arpa` (it is a public suffix), so single sign-on needs `DNS_DOMAIN="home.lan"` or
`"<name>.home.arpa"`; the modules say so if it is not.

`DASH_AUTH="sso"` puts the dashboard behind the same login: `https://dashboard.<domain>` asks Authelia
(and its second factor, with `SSO_2FA="yes"`), and the dashboard believes the user Authelia signed in only
from that site, by a secret only Caddy's home site carries. Its public site (`DASH_DOMAIN`) and the SSH
tunnel keep the dashboard's own password.

### Plugins, for every service that has them (`plugins`)

Jellyfin plugins, Navidrome plugins, Nextcloud apps, CrowdSec's hub (collections, parsers, scenarios) and
qBittorrent's search plugins, managed in one way: `sudo sf-plugins list jellyfin --catalog`,
`sf-plugins install|remove|enable|disable SERVICE ID`, `sf-plugins config SERVICE ID [--set]` (JSON on stdin),
`sf-plugins restart SERVICE`. The app does the same under Server > Plugins.

What should stay goes in the config (`JELLYFIN_PLUGINS`, `CLOUD_APPS`, `NAVIDROME_PLUGINS`,
`QBIT_SEARCH_PLUGINS`, `CROWDSEC_HUB`) or in your own files, which no run rewrites:

```
/etc/serverforge/plugins/jellyfin/plugins.list         Intro Skipper
/etc/serverforge/plugins/jellyfin/config/<id>.json     {"ApiKey": "..."}         only these keys are set
/etc/serverforge/plugins/navidrome/config/lyrics.json  {"config": {"source": "lrclib"}, "allowed_hosts": "lrclib.net"}
```

Every run installs what is missing and sets the saved settings; nothing is removed behind your back.
Installing from the app (or with `--record`) writes these files for you, and they are backed up, so a
rebuilt server comes back with its plugins. Navidrome plugins are `.ndp` files from an https address and
are installed only with their SHA-256: `sf-plugins inspect navidrome URL` downloads one and shows its
author, the permissions it asks for and the SHA-256, before anything is installed.

**Skip intro.** `JELLYFIN_INTRO_SKIPPER="yes"` adds the Intro Skipper plugin (from its own catalog,
intro-skipper.org): it finds the intros and credits of your episodes, and the players offer to skip them.

**Collections.** Films of a series go into their collection by themselves ("Dune Collection", from TMDB),
in every movie library; `JELLYFIN_AUTO_COLLECTIONS="no"` turns it off.

**Jellyfin themes.** `JELLYFIN_THEME="forge"` dresses Jellyfin's web pages in serverforge's own look (the
app's and the dashboard's: warm charcoal, an ember glow, frosted glass, cards that lift and glow; nothing
loaded from outside). ElegantFin and Finimalism are there too, each pinned to a release and its SHA-256,
with what it loads from outside shown first; `none` is Jellyfin's own. `sudo sf-plugins themes jellyfin`
lists them, `sudo sf-plugins theme jellyfin forge --record` applies one; the app has them under Server >
Plugins > Jellyfin theme. Your own Custom CSS stays. More: [docs/jellyfin-themes.md](docs/jellyfin-themes.md).

### The serverforge app (`gateway`)

`gateway` is the server side of the Android app ([serverforge-app](https://github.com/BadSiliconLabs/serverforge-app)).
Signing in takes a username, a password and a keyfile made for that one device (an Ed25519 key: the
app signs a fresh challenge from the server, so neither a password nor a copied keyfile is enough on
its own). Then the app shows the server's state, the media catalog (requests are recorded with who
asked), the web apps already signed in (the gateway gets the Authelia session for the same user;
Jellyfin opens signed in as the server's admin for admins, and as a Jellyfin user of their own, made on
first use, for family accounts; Jellyseerr with the same account; Navidrome and Audiobookshelf the same way), and
server changes as plan, approval, run: the app shows the dry run's changes in full, and Apply is
refused if the config changed in between.

```
GATEWAY_USERS="admin:admin maria:family"     # family: media and the family apps only
GATEWAY_DEVICES="admin:phone maria:tablet"   # a keyfile each: /etc/serverforge/gateway/keys/
```

Show a keyfile as a QR code for the app (`sudo qrencode -t ANSIUTF8 < /etc/serverforge/gateway/keys/admin-phone.sfkey`),
then delete it from the server. The first passwords are in `/etc/serverforge/gateway/passwords.env`
(`sudo sf-gateway user passwd NAME` to change one). A lost phone: `sudo sf-gateway device revoke admin phone`.
Who did what: `sudo sf-gateway audit`. At home the app reaches it as `https://gateway.<DNS_DOMAIN>` and
trusts only this server's own certificate authority (its fingerprint is in the keyfile); from outside,
set `GATEWAY_DOMAIN` (a public name, a real certificate) or `GATEWAY_URL` (a tunnel). For the
Authelia hand-over the gateway user needs an `SSO_USERS` account with the same name; with
`SSO_2FA="yes"`, Authelia still asks for the code in the app. The API: `schema/gateway.openapi.json`.

Admins also get, in the app: **People** (add family or admins, a keyfile as a QR code for a new phone, a
new password, revoke a device, remove someone); **History** (CPU, memory, disk and network over 6 hours
to a month, sampled every 5 minutes: `sudo sf-gateway history 24` gives the same as JSON); an **SSH
terminal**; the **add-ons'** panels; the **plugins** and **Jellyfin themes**; and **app updates with
rollback** ([docs/updates.md](docs/updates.md)).

## From anywhere, privately: Tailscale (`vpn`)

`VPN_TYPE="tailscale"` instead of WireGuard: no port to open (it works behind CGNAT), and only your own
devices (your tailnet) get in.

```
VPN_TYPE="tailscale"
TAILSCALE_AUTHKEY="tskey-auth-..."      # or join once by hand: sudo tailscale up
TAILSCALE_ROUTES="lan"                  # your home network too (the TV, the printer, the home names)
TAILSCALE_SERVE="jellyfin seerr"        # https://<server>.<tailnet>.ts.net:8096 and :5055, with a real certificate
```

Tailscale is installed from its own signed repository; the key is kept root-only and handed to it as a
file (never on a command line); a server already in the tailnet only gets its settings changed
(`tailscale set`); the firewall opens only on `tailscale0`. `TAILSCALE_SSH="yes"` and
`TAILSCALE_EXIT_NODE="yes"` turn those on. The manual steps say what only the admin console can do: approve
the routes, turn on MagicDNS and HTTPS, and split DNS so `dashboard.<DNS_DOMAIN>` and the other home names
work from anywhere.

## Several connections (`links`)

For a server with more than one way in (Wi-Fi at home and a wired public line, two ISPs, a LAN and a
DMZ): name the connections once, then say which apps answer on which.

```
NET_LINKS="lan=wlan0 wan=eth0"
EXPOSE_jellyfin="lan wan"      # at home over Wi-Fi, and for the world on the wired line
EXPOSE_navidrome="lan"         # music only at home
MEDIA_ROUTES="qbittorrent=proton"   # and qBittorrent's own traffic through a VPN tunnel
```

- **Per-app reachability**: an exposed app is published on all IPv4 addresses (IPv6 stays off) and
  `sf-links` accepts new connections to it only from its links, in Docker's `DOCKER-USER` chain
  (Docker's published ports go around ufw). The filter is in place before Docker starts, rules are
  swapped without an unfiltered moment, and `media` refuses to publish an app on all addresses if
  the filter for it is not configured.
- **Replies leave the way they came in**: each link gets its own routing table; new connections are
  marked with the link they arrived on (low byte of the mark only, so Tailscale and others are not
  disturbed) and their replies, from containers or from the host, use that link's table. Without
  this, a request on the wired line answered over the Wi-Fi's default route never arrives.
- **Follows the network**: the `sf-links` service redoes the routing when an address or route changes
  (DHCP) and checks the firewall rules every minute. The main routing table is never touched; an
  empty link table falls through to it. `sudo sf-links status` shows it all; `NET_LINKS=""` removes it.
- Tested on a VM with two network cards: Jellyfin on one link only, then both; SSH unaffected.

## Alerts (`notify`)

The server tells you when it needs you, once when something breaks and once when it is fixed:

- **Channels**: [ntfy](https://ntfy.sh) (phone/desktop push, quickest to set up), Telegram, and e-mail
  through your provider's SMTP server. `sudo sf-notify -t Title message` sends to all of them; tokens
  and passwords are passed through stdin and root-only files, never on a command line.
- **System mail is delivered**: with `NOTIFY_SMTP_HOST`, msmtp becomes the system's `sendmail`, so
  mail from cron, unattended-upgrades (on errors) and smartd reaches `NOTIFY_EMAIL`.
- **Health checks** (`sf-health`, every 15 minutes): failed services, disks over `NOTIFY_DISK_PCT`,
  degraded RAID, SMART failures, a failed backup or none for `NOTIFY_BACKUP_MAX_AGE_H`, VPN tunnels
  down, a reboot waiting. Each problem is reported once, again only if it gets worse (a disk
  filling further), and once when it is resolved. A daily digest at 08:30 lists fail2ban bans and
  what is still open. `sudo sf-health --status` shows it any time.
- A **test message** goes out whenever the channels change; if it does not get through, the module
  fails, so a typo in a token does not leave you without alerts.

## Storage pool (`pool`)

The usual media-server storage, instead of RAID: disks of any size, added one at a time.

- **mergerfs** shows the data disks (each mounted on its own, `/mnt/sf-data1`, `2`...) as one folder,
  `POOL_MOUNT`. New files go to the disk with the most free space. A dead disk loses only its own
  files, and the others keep working.
- **SnapRAID** keeps parity on `POOL_PARITY` and syncs it every night. Before syncing, `sf-snapraid`
  checks what changed: if more than `POOL_DELETE_LIMIT` files disappeared (a dead disk, a mistake), it
  does not sync, because that would write the loss into the parity, and tells you instead. You then
  get the files back with `sudo snapraid fix -m` (or confirm with `sudo sf-snapraid --force`). A weekly
  scrub checks 8% of the data, so every block is read about every three months.
- **Safety**: a disk that has a filesystem is used as it is, and its data stays. A blank disk is
  formatted only with `POOL_FORMAT=yes`. The system disk and disks mounted elsewhere are refused.
  fstab names disks by UUID, with `nofail`, so a missing disk does not stop the boot.
- **Quiet and cooler**: `POOL_SPINDOWN="20"` spins the pool's disks down after 20 idle minutes (data and
  parity; never an SSD or the system disk). The nightly sync, a library scan or someone watching wakes
  them. Name the disks `/dev/disk/by-id/...` in `POOL_DISKS`, as sdX names can change at boot.
- Tested on a VM with three disks: 120 files spread over two disks, synced; one disk "died" (60 files
  gone); the nightly run refused to sync and said why; `snapraid fix` brought all 120 back, checksums
  identical.

## UPS (`ups`)

Plug the UPS in by USB and add `ups`: NUT watches it (standalone, upsd on localhost only, a generated
monitor password). On battery you get a message (with `notify`); on "battery low" the server shuts
down cleanly, and you are told; back on mains, a lost connection to the UPS and a battery to replace
are reported too. upsmon runs as the unprivileged `nut` user, so it only drops events in a spool that
a root service sends on: the alert channels' secrets stay root-only. Tested on a VM with NUT's
simulated UPS: power cut, mains back, battery low (the shutdown command ran), each one a message.

## Hardware transcoding (`gpu`)

A server with an Intel integrated GPU (Iris Xe, UHD, Arc) or an AMD GPU can convert video for phones,
browsers and slow connections in hardware: several streams at once, at a few watts, instead of
loading every CPU core.

- **Finds the GPU** in sysfs (vendor, model, kernel driver, render node). With several, the first
  Intel one wins, then AMD (`GPU_DEVICE="renderD129"` to choose). An NVIDIA card is reported but not
  set up yet.
- **Installs what it needs**: Intel's iHD VA-API driver (the non-free build when the distribution
  offers it: it adds encoders), the GPU firmware, `vainfo` and `intel_gpu_top`; Mesa for AMD.
- **GuC/HuC on Intel Gen9-Gen11** (Skylake to Ice Lake): when the HuC is not running, it sets
  `i915 enable_guc=2` for low-power encoding and asks for one reboot. Iris Xe and Arc load it by
  themselves. `GPU_INTEL_GUC="no"` leaves the kernel alone.
- **Checks it** with `vainfo` and records exactly what it decodes and encodes (H.264, HEVC 8/10-bit,
  VP9, AV1, low-power) in `/etc/serverforge/gpu/gpu.json`. A GPU that `vainfo` cannot use fails the
  module, with `vainfo`'s own words.
- **Puts it to work**:
  - **Jellyfin** (`medialink`): Intel QuickSync (or VA-API on AMD) on that device, hardware decoding
    for exactly those codecs, HEVC/AV1 encoding when the GPU can, low-power encoders where the HuC
    runs. Only the encoding settings this Jellyfin has are touched (`JELLYFIN_HW_ACCEL="no"` to keep
    yours).
  - **Immich** (`photos`): the render node in its container and `ffmpeg.accel` = `qsv`/`vaapi`
    (`PHOTOS_HW_ACCEL="no"` to skip).
  - **Live TV** (`iptv`) gets `/dev/dri` as before; pick the device in Tunarr/ErsatzTV's settings.
  - The **anvil screen** shows the GPU and what it encodes.

The wizard adds `gpu` by itself when you pick the media server, live TV or photos on a machine that
has a GPU.

## Watching at home, and VPN tunnels for apps (`media`)

- **Jellyfin on your home network**: `JELLYFIN_BIND="lan"` publishes Jellyfin on this server's LAN
  address too (`http://<server>:8096`), so TVs, phones and the Jellyfin apps at home can use it. The
  other apps stay on localhost. `JELLYFIN_DOMAIN="watch.example.com"` (with the `caddy` module)
  publishes it over HTTPS for use away from home.
- **Music on your phone**: add `navidrome` (and `lidarr`) to `MEDIA_SERVICES`. Navidrome streams
  `MEDIA_ROOT/music` to Subsonic apps (Symfonium, Feishin, Substreamer, DSub, play:Sub);
  `medialink` creates its admin and gives Lidarr a Subsonic connection, so new albums appear right
  after import. `NAVIDROME_BIND="lan"` / `NAVIDROME_DOMAIN` work like Jellyfin's.
- **Books and podcasts**: `audiobookshelf` in `MEDIA_SERVICES` (`MEDIA_ROOT/audiobooks`, `/podcasts`).
- **Who watched what**: `jellystat` in `MEDIA_SERVICES` (Jellyfin's statistics, port 3003, with its own Postgres):
  medialink gives it an API key of its own in Jellyfin and makes its admin (`JS_USER` / `JS_PASS` in
  `/etc/serverforge/media/credentials.env`).
- **Archived releases**: `unpackerr` unpacks them for Sonarr/Radarr/Lidarr (`medialink` gives it their keys).
- **Image versions**: the apps follow `:latest`; `MEDIA_IMAGE_<APP>` pins one to a version you trust.
  Every week `sf-image-updates` (docker module) downloads newer images for serverforge's apps, restarts
  nothing, and tells you which apps can be updated (`DOCKER_UPDATE_CHECK`). Update one from the app (the
  app's page > Update) or with `sudo sf-app-update <container>`: if the new one does not come up healthy,
  the old image is put back by itself. `DOCKER_AUTO_UPDATE="yes"` lets the weekly check do that for every app.
- **Disk-space guard**: below `MEDIA_MIN_FREE_GB` free on `MEDIA_ROOT` (default 20), qBittorrent and
  SABnzbd are paused (and you are told, with `notify`); they resume by themselves above 25% more.
- **Download schedules and seeding limits**: `QBIT_SLOW_HOURS="08:00-23:00"` with `QBIT_SLOW_DL_KB` /
  `QBIT_SLOW_UP_KB` (full speed the rest of the time), global `QBIT_DL_LIMIT_KB` / `QBIT_UP_LIMIT_KB`,
  and `QBIT_SEED_RATIO` / `QBIT_SEED_DAYS` then `QBIT_SEED_DONE=stop|remove`.
- **VPN tunnels per app**: `MEDIA_ROUTES="qbittorrent=proton"` sends qBittorrent's traffic through
  the tunnel `proton`; apps not listed go out directly. Each tunnel is a
  [gluetun](https://github.com/qdm12/gluetun) container (pinned version) configured by
  `/etc/serverforge/tunnels/<name>.env`: ProtonVPN, Mullvad, PIA and ~30 other providers, or your own
  WireGuard/OpenVPN server. The first run writes a commented template there and stops until you
  fill it in. Several tunnels can coexist (`qbittorrent=proton prowlarr=mine`).
  - A routed app shares its tunnel's network: if the tunnel is down, the app has **no connection at
    all** (gluetun's firewall is the kill switch). A route to a tunnel that is not configured stops the
    module, so the app is never started unprotected.
  - Nothing else changes: the tunnel publishes the app's port and answers to the app's name, so the
    *arr apps still reach `qbittorrent:8080`, and you still open `http://127.0.0.1:8080`.
  - Check the address an app uses: `sudo docker exec media-tunnel-proton-1 wget -qO- https://ipinfo.io/ip`.

## Your library catalog (`medialib`)

A database of everything you have, separate from Jellyfin and Navidrome, so it survives a reset of
either and answers questions they don't:

```
$ medialib stats
412 movies, 3210 episodes of 41 shows, 9120 tracks on 702 albums by 233 artists
8.43 TB, 6120.4 hours
resolution: 301 1080p, 88 2160p, 42 720p, 3 SD
video:      2410 h264, 1205 hevc (96 HDR)
$ medialib missing-subs it          # what has no Italian subtitles, embedded or as a file
$ medialib search severance
$ medialib export --csv library.csv
```

- **What it knows** about each file: title, year, show/season/episode, artist/album/track (from the
  tags), size, duration, resolution, video codec, 10-bit/HDR, audio and subtitle languages (ffprobe),
  external subtitle files, and the TMDB/TVDB/IMDb/MusicBrainz ids the *arr apps report.
- **Always up to date**: Sonarr, Radarr and Lidarr run a tiny script on every import, upgrade, rename
  and delete (`medialink` adds it as a "Custom Script" connection). The event lands in
  `$MEDIA_ROOT/.medialib/inbox` and is applied at once by a systemd path unit; nothing needs network
  access between the containers and the host, and events wait if anything is down. An hourly
  incremental scan catches files you add by hand (only new or changed files are probed).
- **Reading it**: the `medialib` command, a JSON API on `127.0.0.1:8787`
  (`/api/stats`, `/api/items?q=&kind=`, `/api/missing-subs?lang=`, `/api/item/<id>`), CSV export.
  The database (`$MEDIA_CONFIG_ROOT/medialib/library.db`) is backed up with the rest.
- **The catalog: what you have, what you want, what exists.** Besides your files, medialib keeps the
  titles you care about, each with a status: **have it**, **wanted** (asked for: being searched and
  downloaded), **known** (it exists and is recorded, you chose not to download it), **unavailable**
  (wanted, nothing arrived for 30 days; still monitored).

  ```bash
  sudo medialib want "Dune" --year 2021          # download it (a show: --kind show; an album: --kind album --artist ...)
  sudo medialib know "Dune: Part Three"          # record it, don't download it
  sudo medialib want --entry 12                  # a known title: download it after all
  sudo medialib titles --status known            # the list (wanted, known, unavailable, have)
  sudo medialib related "Dune"                   # the film series, in order, with what you have
  sudo medialib franchise MCU                    # every MCU film and show, have it / wanted / known
  sudo medialib franchise MCU --source keyword:180547 --want missing   # ... and get the rest
  sudo medialib import watchlist.csv             # an IMDb/Letterboxd CSV, a Trakt JSON export, or one title per line
  sudo medialib import mylist.txt --known        # ... recorded, not downloaded
  ```

  - **With Jellyseerr** (installed with the media stack): every request made there lands on the list
    (with who asked), and the movies and shows you want here become Jellyseerr requests, so the whole
    family sees one list. Albums go to Lidarr (Jellyseerr has no music). Without Jellyseerr, movies and
    shows go straight to Radarr/Sonarr (`MEDIALIB_QUALITY` picks the quality profile by name).
  - **Film series fill themselves in**: once a day, for the movies you have, the rest of their series
    is recorded as known, so `related` (and the dashboard) can tell you a prequel exists that you never
    downloaded.
  - **Franchises**: a name ("MCU", "Star Wars") finds TMDB's collection (one film series), keyword (a whole
    universe, films and shows) or studio; you pick what you want from the list.
  - **Only exact matches**: a plain title is only taken when it is unambiguous ("Dune" alone is several
    films: you get the candidates, then use the year or the id). Lists work by id, so nothing is guessed.
  - **Where the data comes from**: TMDB with your free key (`MEDIALIB_TMDB_KEY`), else Jellyseerr (which
    serves TMDB's data without a key), else Radarr/Sonarr/Lidarr. Franchises by keyword need TMDB or
    Jellyseerr.
  - **The dashboard** has it all under "Media": find (posters), your library, the list, franchises with
    checkboxes. Posters come through the dashboard, so the page loads nothing from other sites.
  - **AI agents**: the MCP server has `media_search`, `media_titles`, `media_related`, `media_franchise`,
    `media_want`, `media_want_many`, `media_know`, `media_set_status`.

## Media stack wiring (`medialink`)

Use it together with `media`. It waits for each app, reads its API key itself, and configures
everything through the apps' own APIs:

- **qBittorrent**: sets a generated web login (kept in `credentials.env`) and the save path.
- **SABnzbd**: whitelists the `sabnzbd` hostname, sets download dirs and per-app categories, adds your usenet providers.
- **Sonarr / Radarr / Lidarr**: root folders and the qBittorrent + SABnzbd download clients, with the right categories.
- **Prowlarr**: registers Sonarr/Radarr/Lidarr (so indexers sync to them automatically), adds a FlareSolverr proxy if enabled, and adds your indexers.
- **Jellyfin**: runs the first-run wizard (admin login generated), registers extra plugin repositories, installs the plugins in `JELLYFIN_PLUGINS`, restarts once to activate them, and creates the libraries.
- **Logins**: Sonarr/Radarr/Lidarr/Prowlarr get a web login (one generated login, `ARR_USER`/`ARR_PASS`), so nothing is open on your network.
- **Jellyseerr** (best effort): signs in through Jellyfin, syncs libraries, connects Sonarr/Radarr. If it cannot finish, its manual wizard step comes back.

It builds each entry from the app's own `/schema`, so it adapts to the installed version, and it
updates entries in place on re-runs (no duplicates).

### Your external accounts

Anything that is yours (indexer keys, usenet login) is read from root-only files in `ML_DIR`
(`/etc/serverforge/media`). If they are empty and you run interactively you are prompted
(secrets are not echoed); with `-y` they are skipped and listed at the end.

`indexers.list`, one per line, `#` for comments:

```
# type|name|url|flags|apikey-or-fields
newznab|NZBgeek|https://api.nzbgeek.info||YOUR_API_KEY
torznab|MyTracker|https://tracker.example/api|flare|YOUR_API_KEY
public|1337x|-|flare|
definition|SomePrivateSite|-||username=me;password=secret
```

- `type`: `newznab` (usenet), `torznab` (torrent), `public` (a built-in Prowlarr tracker definition, no login), `definition` (built-in definition that needs fields; `key=value;key=value`, field names as in Prowlarr's UI).
- `flags`: `flare` routes that indexer through FlareSolverr (needs `flaresolverr` in `MEDIA_SERVICES`).
- The last column may contain `|`; the first ones may not.

`usenet.list`: `name|host|port|ssl(1/0)|connections|username|password`.

Re-run any time after editing the files: `sudo ./setup.sh -c config.env -m medialink -y`.
Changed your mind about being prompted? Delete `usenet.skip` / `indexers.skip` in `ML_DIR`.

`RECYCLARR="1080p"` (or `2160p`) brings the TRaSH guides' quality profiles and custom formats into Sonarr
("WEB-1080p") and Radarr ("HD Bluray + WEB"), synced every day by Recyclarr, so they prefer good releases
(sensible sizes and codecs, no fakes or upscales); Jellyseerr's requests use them. The configs are Recyclarr's
own templates in `/srv/appdata/recyclarr/configs/`, yours to adjust after the first run.

Bazarr is connected to Sonarr and Radarr, gets a languages profile (`BAZARR_LANGUAGES`) and the subtitle
providers that need no account (`BAZARR_PROVIDERS="auto"`: subtitles inside the files, YIFY, TVsubtitles,
Subf2m); add one with an account of yours (OpenSubtitles.com) in Bazarr for better matches.

Not automated: anything that needs an account you have not given it. If you finished
Jellyfin's wizard by hand before running this, put an admin `JF_USER` / `JF_PASS` into
`credentials.env` so it can manage plugins and libraries.

## Live TV channels (`iptv`)

Turns the Jellyfin library into channels you tune into mid-programme: themed channels, a series
in order, movie blocks, music, filler and blank spots, with a guide, in every Jellyfin app.

- **Engine**: [Tunarr](https://tunarr.com) by default (drag-and-drop scheduling, emulates an
  HDHomeRun tuner). `IPTV_ENGINE=ersatztv` uses [ErsatzTV](https://ersatztv.org) instead (more
  scheduling options; its image is pinned, because ErsatzTV does not support downgrades).
- **How it is wired**: the engine is its own compose project (`$IPTV_CONFIG_ROOT/compose.yaml`)
  on the media stack's network, so it reaches Jellyfin at `http://jellyfin:8096` and Jellyfin
  reaches it at `http://tunarr:8000` (or `http://ersatztv:8409`). It is not added to the media
  compose file, which `media` rewrites on every run.
- **Media** is mounted read-only at `/data`, the same path Jellyfin uses, so the engine reads
  files from disk with no path mapping. A filler folder outside `MEDIA_ROOT` is mounted at `/filler`.
- **GPU**: `/dev/dri` is passed through when the host has it (`IPTV_HW_ACCEL=yes`).
- **Private by default**: the UI is on `127.0.0.1` because it has no login. Viewers never need
  it: Jellyfin streams the channels to its apps.
- **Backups**: the engine's folder is registered with `backup` (Tunarr also keeps daily backups in it).
- **Switching engines** removes the old container and keeps its channels in
  `$IPTV_CONFIG_ROOT/<engine>`; switch back to get them. The new engine starts empty.

What stays manual (printed after the run, with the exact URLs): creating a Jellyfin API key and
adding Jellyfin as a source in the engine, building the channels, and adding the tuner
(`HD Homerun`) and the XMLTV guide in Jellyfin's Live TV settings.

## Live manual steps

Some things cannot or should not be automated (your accounts, router/DNS settings, provider
firewalls). Instead of leaving you to guess, each module records exactly what is **still**
needed right after it runs, filled in with this server's real IP, ports, usernames and paths,
and `setup.sh` prints it all at the end:

```
=================== MANUAL STEPS: what could not be automated ===================
== SSH ==
  - BEFORE you close this session, open a SECOND terminal ... ssh -p 22 admin@203.0.113.7
== Media apps: finish the parts that need YOUR accounts ==
  1. Open the web UIs from YOUR computer ... ssh -N -L 8096:127.0.0.1:8096 ... admin@203.0.113.7
  ...
```

- The steps are **live**: they check the real state first, so a step disappears once it is done
  (the Samba-password step after `smbpasswd`, the indexer step after you add indexers, the
  Jellyseerr wizard once it is set up). Re-run a module and its note is refreshed.
- Show what is still pending any time, without running anything: `sudo ./setup.sh --steps`
  (also saved as `/var/lib/serverforge/NEXT-STEPS.txt`).
- Behind a home router, notes that involve DNS or port forwarding name both your public address
  and the LAN address to forward to.
- Secrets are never printed: API keys appear as a `sudo sed ...` command to run, and generated logins
  as a pointer to the root-only credentials file.
- Add notes for your own module by defining `steps_<module>()` in `lib/steps.sh` (use `_s_emit`).

## Your own Google / Microsoft suite (`cloud`, `photos`)

| Instead of | You get | Module |
|------------|---------|--------|
| Google Drive, OneDrive, Dropbox | Nextcloud Files: sync clients for Windows/macOS/Linux, phone apps, sharing links, WebDAV | `cloud` |
| Docs/Sheets/Slides, Word/Excel/PowerPoint | Collabora Online inside Nextcloud: edit .docx .xlsx .pptx .odt in the browser, together | `cloud` |
| Google Calendar/Contacts, Outlook | Nextcloud Calendar + Contacts (CalDAV/CardDAV: phones, Thunderbird, Outlook plugins) | `cloud` |
| Keep, Tasks, Trello, Forms | Notes, Tasks, Deck, Forms | `cloud` |
| Google Photos, iCloud Photos | Immich: automatic phone backup, timeline, albums, sharing, faces, smart search | `photos` |

Everything is set up through the apps' own APIs and `occ`, with nothing to click:
- **Nextcloud**: PostgreSQL, Valkey (Redis) and a background-jobs container, installed on first start; trusted
  domains, proxy and HTTPS settings, cron jobs, phone region, database indices; the apps in `CLOUD_APPS`;
  family accounts from `CLOUD_USERS` with generated first passwords.
- **Office**: Collabora is wired to Nextcloud on their private network (`richdocuments:activate-config`) and
  announces the address browsers use. With a domain it shares Nextcloud's, so there is no second certificate.
- **Immich**: its own release compose file; admin and `PHOTOS_USERS` accounts created through its API (each must
  change the generated password); public address for share links; machine learning on or off (`PHOTOS_ML`).
- **Access**: `*_DOMAIN` publishes over HTTPS through Caddy (reachable everywhere, phones included). Without a
  domain, `*_BIND=lan` makes it reachable on your LAN only, and the default `127.0.0.1` keeps it to an SSH
  tunnel. Nothing is ever published on all addresses (Docker would bypass the firewall).
- **Secrets**: generated, kept in `/etc/serverforge/cloud|photos` (root-only), handed to containers as Docker
  secrets or a 0600 `.env`, never on a command line.
- **Backups**: both register with the `backup` module (below). Nextcloud gets a `pg_dump` before every backup
  and Immich already dumps its database daily into the library, so live database files are excluded.

The live steps then say exactly how to connect each device (desktop client, phone apps, DAVx5 / iPhone
settings for calendar and contacts, the Immich app) and how to import from Google Takeout.

### Backups of everything (`backup`)

Modules register what they need in `/etc/serverforge/backup.d`, and the backup script reads it on every run:
`NAME.paths` (extra paths), `NAME.exclude` (restic exclude patterns), `NAME.sh` (runs before the backup, for
example a database dump). A failed step fails the run, so it shows up as a failed unit (also on the dashboard),
but the files are still backed up.

## Dashboard and Docker UI (both optional)

Add `dockerui` and/or `dashboard` to `MODULES`.

**Dashboard** (`dashboard`): one page that lists every web service and open port on the server (with links),
server status (CPU, memory, load, uptime, temperatures), disks and RAID, Docker containers, and a live
btop-style process view. It is read-only and sits behind a login. It looks like the app (a status card,
ring gauges, the ember accent, light or dark as your system is): both take their look from
`design/tokens.json` ([docs/design.md](docs/design.md)).
- Runs as an unprivileged, sandboxed systemd service (no capabilities, read-only filesystem, syscall
  filter) on `127.0.0.1:8880`. Reach it with an SSH tunnel or a VPN, or set `DASH_DOMAIN` to serve it
  over HTTPS through Caddy.
- Password: `DASH_PASSWORD`, or generated and saved in `/etc/serverforge/dashboard/password` (only a
  hash is given to the service). PBKDF2 hashes, at most two checks at a time, 5 failures per address
  per 10 minutes, sessions expire after 12 hours.
- The web app never gets the Docker socket (that would make it root-equivalent): a separate, sandboxed
  root service writes the container list to a file every 10 s. `DASH_DOCKER=no` removes it.
- When it listens on localhost only, requests must name localhost (or `DASH_DOMAIN`, or
  `DASH_ALLOWED_HOSTS`) as their host, so a web page you visit cannot reach it through your SSH tunnel
  (DNS rebinding). `X-Forwarded-*` headers are only believed behind its own Caddy site.
- Add your own cards with `DASH_LINKS="Router|http://192.168.1.1|gateway;..."`.
- What was done from it (sign-ins, failed sign-ins, media requests): System > *What was done here*, kept
  in `/var/lib/serverforge-dash/audit.jsonl` (root and the dashboard only; the newest ~2000 entries).
- Installable on a phone (Add to home screen) when you reach it over HTTPS (`DASH_DOMAIN`) or the SSH
  tunnel: it opens like an app, and shows an offline page when the server does not answer. Nothing of the
  dashboard's data is kept on the phone.

**Docker UI** (`dockerui`): Portainer CE on `127.0.0.1:9000`, with the local Docker already connected and the
admin account created through its API (it locks itself if left unconfigured, so this also avoids that trap).
Login is in `/etc/serverforge/dockerui/credentials.env`. It controls Docker, which means root on this machine:
keep it on localhost, a VPN or HTTPS.

## What is automated, and what is left

Interactive runs ask for what only you know (sudo password, SSH key or GitHub username, Samba password,
indexers, Usenet); with `-y` it generates credentials, stores them root-only, and lists the rest.
- SSH key from a pasted key, a URL or `ADMIN_GITHUB_USER`; sudo password prompt, or
  `ADMIN_PASSWORD_HASH` (from `openssl passwd -6`) for unattended runs.
- Samba password set through `smbpasswd -s` (prompted or generated). SMB/NFS are allowed from your
  detected LAN and your VPN subnet, in Samba and in the firewall; never from the internet.
- WireGuard: `WG_CLIENTS="phone laptop"` creates keys, preshared keys, addresses, peers and
  `/etc/wireguard/clients/<name>.conf` (+ QR). Clients route the VPN subnet and your home LAN
  (`WG_ALLOWED_IPS` / `WG_FULL_TUNNEL` to change that). Behind NAT the public address is looked up
  for the endpoint; set `WG_ENDPOINT` to a DNS name if yours changes.
- Backups: with no repository configured, a local one and a generated password are used (and flagged:
  off-site is better). Cloud credentials go in `/etc/restic/env.local`; the app's Backups screen
  sets up B2, S3 or a friend's server over SFTP for you (keys there, the repository through a plan). The repository is created by
  setup.sh only, so an unmounted backup disk makes the backup fail instead of silently starting a new
  repository on the system disk.
- Media stack: see above. Router port forwarding, DNS records, and provider firewalls cannot be automated; the live steps say exactly what to do.

Outbound calls: package repositories, the container registries, GitHub (only if you give a GitHub
user for SSH keys, and for oh-my-zsh when `ANVIL_ZSH` is on), and Cloudflare's `https://1.1.1.1/cdn-cgi/trace` to learn this network's public
address when a note or the WireGuard endpoint needs it (set `WG_ENDPOINT` to avoid that).

## Typical profiles

`./setup.sh --template NAME` prints a ready config for each (in `templates/`; every setting in them is
explained in `config.example.env`):

| Template | What |
|---|---|
| `minimal` | a hardened base for any server: SSH by key only, firewall, fail2ban, security updates |
| `docker-host` | a VPS for your containers behind HTTPS (Caddy), alerts, encrypted backups |
| `home-media` | Jellyfin and the *arr apps wired together, library catalog, names and HTTPS at home, single sign-on, dashboard, the app, Tailscale |
| `family-cloud` | Nextcloud (files, office, calendars) and Immich (photos) on your domain, with backups |
| `media-tv` | a media server with live TV channels from your own library, WireGuard from outside |

## Running it with an AI agent

serverforge can be run by an AI agent (Claude Code, Codex, Cursor, Gemini CLI...) on your
instructions: you say what the server should do, the agent writes `config.env`, shows you exactly
what would change, and makes the changes when you say go.

- **`AGENTS.md`** tells agents how: dry run first, your explicit go before every real run, the
  changes that need your own words (RAID erasing disks, SSH changes on the machine they are connected
  through, publishing services, reboots), and secrets that stay on the server. `CLAUDE.md` loads it
  for Claude Code, and `.claude/skills/serverforge` makes Claude Code use it whenever you ask for a
  server to be set up.
- **`--json`** gives agents and scripts one JSON document on stdout instead of the log (which goes to
  stderr): the plan, each module's status, the changes a dry run would make, the end of a failed
  module's output, the manual steps, whether a reboot is needed, and an exit code. With `--json` a run
  must say `-n` or `-y`, so it never stops at a prompt. `--list --json` describes every module and the
  settings it reads.

```bash
sudo ./setup.sh -c config.env -n --json | jq '.modules[] | {name, changes}'   # what would change
sudo ./setup.sh -c config.env -y --json > report.json                         # after your go
```

- **An MCP server** (`mcp/serverforge-mcp`) for agents that do not use a shell: the server (`status`,
  `drift`, `dry_run`, `apply` ...), the media catalog, plugins and Jellyfin themes, add-ons, app updates
  with rollback, and the app's history, people and audit (read only). Every change needs the token its
  preview returned (`apply` only works with the token a `dry_run` of the same config contents and
  modules returned; used once, within 30 minutes), so "dry run first, then apply what the user saw" is
  enforced by the tool, not left to the agent. Every tool: [docs/mcp.md](docs/mcp.md).

  ```bash
  claude mcp add serverforge -- ssh -T admin@myserver sudo /opt/serverforge/mcp/serverforge-mcp
  ```

For example, in Claude Code from a clone of this repository: *"Set up my VPS at 203.0.113.7 as a
Docker host with Caddy for example.com and nightly backups to my B2 bucket; show me the plan first."*

## More documentation

- [docs/mcp.md](docs/mcp.md): the MCP server, every tool, the approval tokens
- [docs/updates.md](docs/updates.md): app updates with automatic rollback, unattended or from the app
- [docs/jellyfin-themes.md](docs/jellyfin-themes.md): Forge and the other Jellyfin themes, and why they are safe
- [docs/design.md](docs/design.md): one look for the dashboard, the app and Jellyfin (`design/tokens.json`)
- [addons/README.md](addons/README.md): add-ons, modules in a folder of their own with a panel in the app
- [AGENTS.md](AGENTS.md): how AI agents operate serverforge; `schema/`: the JSON shapes and the gateway's API

## Extending

Add `modules/<name>.sh` defining `module_<name>()` (line 2 of the file is its `--list`
description), then add `<name>` to `ALL_MODULES` in `setup.sh` at the right place in the order.
Use the helpers in `lib/common.sh`: `run` (dry-run aware), `pkg_install`, `write_file`
(idempotent, sets `FILE_CHANGED`), `write_file_checked` (validates the new content first),
`ensure_line`, `svc_enable_now`, `cfg`, `ufw_active`, `lan_cidr`, `trim`.

- Modules run with `set -Eeuo pipefail` in force: any failing command ends the module. Use
  `|| true` for commands that may fail harmlessly, and end the function with `return 0`.
- Do not pipe into `write_file` (it would run in a subshell); use `<<EOF` or `< <(...)`.
- Never put a secret on a command line: pass it on stdin, in a 0600 file, or through `$ENV` in jq.

## Tested

`tests/run_all.sh` runs everything: `bash -n` + `shellcheck` + Python/JS syntax, then

| Test | What it covers |
|------|----------------|
| `test_units.sh` | shared helpers (network math, validation, checked writes), SSH key checks, `daemon.json` merge, no re-owning of media folders |
| `test_setup.sh` | runner: a failing command stops its module (file:line reported), ordering, de-duplication, a dry run of all 20 other modules, the `--json` reports (valid, stdout only, failures, refusals) |
| `test_ssh.sh` | lockout guards with fake sshd/systemctl/ufw/sudo: key-only, no-sudo user, NOPASSWD, socket activation, port opened first, rollback, not-listening |
| `test_ssh2fa.sh` | two-factor: refused before enroll, secrets never replaced, the sshd drop-in order, PAM changed once and restored exactly |
| `test_vpn.sh` | WireGuard clients: addresses, NAT endpoint, AllowedIPs, idempotency, no private key in the output |
| `test_backup.sh` | real restic: awkward passwords, missing paths, password never rotated, no silent re-init, migration from the old format |
| `test_dockerui.sh` | Portainer admin init against a mock (including the 5-minute lock-out retry) |
| `test_links.sh` | sf-links against a two-link machine (tables, rules, marks, per-app filters and their order, no main-table changes), the module (validation, removal), media publishing exposed apps only with the filter in place |
| `test_dns.sh` | AdGuard Home through a mock of its API: first-run admin, encrypted upstreams, local names (added once, moved with the address, yours kept), LAN-only ports, the Caddy sites for HTTPS at home |
| `test_sso.sh` | Authelia accounts (hashes only, passwords root-only, never on a command line), access rules, session domain, secrets, 2FA, refusing home.arpa; the dns tests check the forward_auth sites |
| `test_mcp.sh` | the MCP server over stdio: handshake, tools, and apply refused without a matching dry-run token (no token, reused, config edited, other modules, expired); a real dry run through it |
| `test_notify.sh` | sf-notify (every channel, no secret on a command line, exit codes), sf-health (each check, one alert per problem, resolved messages, the digest), the module (msmtp, timers, the test message, a broken channel) |
| `test_pool.sh` | the pool on fake disks (data kept, blank formatted only when allowed, system and mounted disks refused, fstab block, snapraid.conf), sf-snapraid holding back after mass deletions, --force, scrub |
| `test_ups.sh` | NUT config (localhost, 0640, password kept), primary/master by NUT version, the event spool and its privilege split |
| `test_gpu.sh` | GPU detection on a fake sysfs, GuC/HuC on and off, the reboot until it takes effect, AMD, failures, dry run; the Arc `vainfo` output comes from a real Intel Arrow Lake iGPU |
| `test_medialib.sh` | the catalog on real tiny media files made with ffmpeg (codecs, 10-bit, languages, tags, external subtitles), incremental scans, *arr events through the inbox, search, missing subtitles, CSV, the API, the module and the real hook script |
| `test_image_updates.sh` | the weekly image check: only serverforge's projects pulled, nothing restarted, only apps with a newer image reported |
| `test_media.sh` | the media compose file: Jellyfin on the LAN or through Caddy, apps routed through VPN tunnels, refusing to start an app whose tunnel is missing, a stable file whatever the order of the routes |
| `test_medialink.sh` | the whole media wiring, twice, against mocks of every API, plus the live steps |
| `test_wizard.sh` | the interactive setup with scripted answers: validation, added dependencies, the saved file, the chained dry run, editing an existing file |
| `test_anvil.sh` | the OS name on Debian/Ubuntu/plain-file layouts (upgrades, odd characters, restore), the screen (report, alignment, ASCII, login mode), the zsh theme and generated zshrc in a real zsh, the module in a scratch root: idempotency, an existing `~/.zshrc` left alone, turning it off, dry run |
| `test_iptv.sh` | Tunarr/ErsatzTV with a fake Docker: dry run changes nothing, compose file, re-run makes no changes, engine switch, refusals, steps |
| `test_cloud.sh` | Nextcloud + Collabora against a fake Docker/`occ`: secrets, settings, apps, office wiring, users, Caddy, backups, idempotency |
| `test_photos.sh` | Immich against a mock of its API: admin sign-up, settings, family accounts, Caddy, backups, an admin it did not create |
| `test_apps.sh` | Vaultwarden/Syncthing/Paperless compose (bindings, LAN-only sync ports, sign-ups off, secrets never in the compose file), local names |
| `test_dashboard.sh` | the dashboard app: auth, rate limits (also behind a proxy and in parallel), Host check, headers, discovery, Docker snapshot |
| `test_dashboard_gpu.sh` | the GPU load: intel_gpu_top's streamed JSON, AMD's sysfs, nvidia-smi, the snapshot service and its errors |
| `test_dashboard_module.sh` | installs the dashboard for real with a fake systemctl (`--system` only: it creates a user and files) |

Where a real `docker compose` and `caddy` are installed, `test_cloud.sh` and `test_photos.sh` also
check the compose files they generate against the compose schema, and their Caddy sites with
`caddy validate`. They skip those checks otherwise.

CI (`.github/workflows/ci.yml`) installs both (and zsh, for the theme) and runs `sudo tests/run_all.sh --system` on Ubuntu 24.04.

`tests/vm/e2e.sh` is the real thing: a fresh Debian 12, Ubuntu 24.04 or AlmaLinux 9 (`E2E_OS`) cloud image under QEMU, serverforge run on it
as a user would (dry run, real run, SSH moved to a new port and logged into again, a second run with
no drift, the login screen, `--status`, Docker), then the agent workflow: an MCP client drives the MCP
server on the VM as an AI agent would, and the refusals (no dry run, a token used twice, a config changed
after its dry run) are checked. `.github/workflows/vm-e2e.yml` runs it for every release tag and on demand;
it also runs locally (`QEMU`, `QEMU_IMG`, `E2E_IMAGE`, `E2E_MODULES`, `E2E_PORT`/`E2E_NEWPORT`).
`E2E_UPGRADE_FROM=1.11.0` sets that release up first and runs this code over it (the upgrade test; the release
workflow upgrades from the release before).

The mocks follow the Sonarr/Radarr/Prowlarr v3/v1, qBittorrent v2, SABnzbd, Jellyfin 10.x,
Jellyseerr, Portainer, Nextcloud `occ` and Immich v3 APIs (the last two checked against their
current source); real versions can differ, in which case the module fails loudly with the HTTP
error. The destructive and service-starting paths (RAID, WireGuard interfaces, Docker installs,
firewall enable, sshd reloads, the Nextcloud/Collabora/Immich containers) were not executed on a
real server: try them on a throwaway VM first.

## License

serverforge is free software under the [GNU AGPL-3.0-or-later](LICENSE), with one additional term
(AGPL section 7(b), see [NOTICE](NOTICE)): copies and modified versions, including ones offered over
a network, keep the credit "Based on serverforge by BadSiliconLabs" in their documentation and in
`setup.sh --help`. Contributions: [CONTRIBUTING.md](CONTRIBUTING.md). Security reports:
[SECURITY.md](SECURITY.md).
