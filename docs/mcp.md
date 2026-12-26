# The MCP server (`mcp/serverforge-mcp`)

serverforge for AI agents that do not use a shell: an MCP server over stdio, run on the server as root
(or with `SF_MCP_SUDO=1` for `sudo -n`). Standard library only.

```bash
# Claude Code, from your laptop
claude mcp add serverforge -- ssh -T admin@myserver sudo /opt/serverforge/mcp/serverforge-mcp
```

The rules are the ones in [AGENTS.md](../AGENTS.md): the user decides, a dry run comes first, and
some changes need the user's own words. The MCP server enforces the order itself: every tool that
changes something needs an **approval token** from its preview, for exactly the same change, used once,
within 30 minutes (`SF_MCP_TOKEN_TTL`), in the same server process. A token proves a preview happened;
showing it to the user and getting their yes is still the agent's job.

## Tools

### The server (setup.sh)

| Tool | What it does |
|---|---|
| `list_modules` | every module, what it does, baseline or destructive, the settings it reads |
| `templates(name?)` | ready configs for common setups: the list, or one config's text to start `config.env` from |
| `status` | system summary, health problems, connections, containers (with `update_ready`), pending steps |
| `pending_steps` | the manual steps still waiting (pass them on word for word) |
| `drift` | managed files edited by hand or removed (the next run puts them back) |
| `dry_run(config, modules?)` | what a run would change; returns an `approval_token` |
| `apply(config, modules?, approval_token)` | the real run: same config contents and modules as the dry run |

### The media catalog (medialib, when installed)

`media_search`, `media_titles`, `media_related`, `media_franchise`, `media_want`, `media_want_many`,
`media_know`, `media_set_status`, `media_import`. Requests use the user's bandwidth and disk: name the
exact titles, and that they go to Jellyseerr / Radarr / Sonarr / Lidarr, and wait for their yes.

### Plugins and Jellyfin themes (the plugins module)

| Tool | What it does |
|---|---|
| `plugins_list(service?, catalog?)` | the services with plugins; a service's installed (and installable) plugins |
| `plugins_inspect(service, source)` | a Navidrome `.ndp` from an https address: author, permissions, SHA-256 |
| `jellyfin_themes` | Jellyfin's themes (Forge and pinned community themes), what each loads from outside, which is on |
| `plugins_preview(service, action, id, ...)` | what a change would do; returns an `approval_token` |
| `plugins_change(..., approval_token)` | that change, recorded so every serverforge run keeps it |

`action` is `install`, `remove`, `enable`, `disable`, `config`, `restart`, or `theme` (service
`jellyfin`, `id` a theme from `jellyfin_themes`, `none`, or an `https://....css` address with its
`sha256`). A theme's preview shows where it comes from, its SHA-256 and what it loads from outside.
See [Jellyfin themes](jellyfin-themes.md).

### Add-ons

`addons_list`, `addon_panel`, `addon_read` (read-only actions), `addon_preview` (an `approval_token`),
`addon_run`. An action changes the add-on (stops a game server, bans a player, restores a backup).

### The apps' updates (the docker module)

| Tool | What it does |
|---|---|
| `app_updates` | the apps with a newer image already downloaded by the weekly check |
| `app_update_preview(name)` | what updating it does; returns an `approval_token` |
| `app_update(name, approval_token)` | recreate it on the new image; back to the old one by itself if it fails |

`app_update` answers `result: updated`, `rolled_back` (the new image did not come up; the old one runs
again; `log` has its last lines) or `rollback_failed`. An update restarts the app: say which, and wait
for yes. See [Updates with rollback](updates.md).

### The app's gateway (read only)

| Tool | What it does |
|---|---|
| `backups` | where the backups go (kind, host or path: never a password), off-site or not, the last run, the next, the size |
| `history(hours?)` | CPU, memory, disk (%) and network (bytes/s) over time, sampled every 5 minutes |
| `people` | the app's accounts (admins, family) and their devices, last seen; no keys or passwords |
| `audit(n?)` | what was done through the app, newest first |

## Settings (environment)

| Variable | Default |
|---|---|
| `SF_MCP_SETUP` | `../setup.sh` next to the server |
| `SF_MCP_PLUGINS` | `/usr/local/sbin/sf-plugins` |
| `SF_MCP_APP_UPDATE` | `/usr/local/sbin/sf-app-update` |
| `SF_MCP_GATEWAY` | `/usr/local/sbin/sf-gateway` |
| `SF_MCP_MEDIALIB_URL` | medialib's port from `/etc/serverforge/medialib/medialib.env` |
| `SF_MCP_ADDONS_SHIPPED`, `SF_MCP_ADDONS_OWN` | `../addons`, `/etc/serverforge/addons` |
| `SF_MCP_TOKEN_TTL` | `1800` seconds |
| `SF_MCP_SUDO` | `1`: run the tools with `sudo -n` when not root |

Tests: `tests/test_mcp.sh` (the handshake, every tool against fakes, and the token rules).
