# Add-ons

An add-on is a serverforge module that lives in a folder of its own, with a panel in the app. Use one
for anything you want on the server and want to manage from your phone: a game server, a home
automation hub, a bot.

- `addons/<name>/` ships with serverforge (here: `minecraft`).
- `/etc/serverforge/addons/<name>/` holds your own. Add-ons run as root, so this folder, the add-on's
  folder and its files must belong to root and not be writable by anyone else, or serverforge skips the
  add-on (with a warning). Keep it under version control somewhere; the backups include `/etc/serverforge`.

Turn one on by adding its name to `MODULES`, like any module. It runs after the built-in modules (so
Docker, Caddy and the rest are there) and before `backup` (so `backup_paths` puts its data in the backups).

## The folder

```
myaddon/
  module.sh      the module: module_myaddon(), and optionally steps_myaddon and remove_myaddon
  addon.json     its panel in the app
  actions/       what the panel's buttons run (executables, named by the action's id)
```

The name: 2 to 24 lower-case letters and digits, not the name of a built-in module.

### module.sh

Exactly like a file in `modules/`: line 2 is `# myaddon: one line about it`, settings come from `cfg`,
and every change goes through the helpers in `lib/common.sh` (`run`, `write_file`, `pkg_install`,
`backup_paths`, `publish_ip`...) so that a dry run (`-n`) shows it and stays truthful. Validate every
setting before you change anything; `die` with a message that says what to set. `--remove myaddon` stops
what it recorded (systemd units and compose files it wrote) and calls `remove_myaddon` if you define it.

Write down for the panel's actions whatever they need (a container name, a folder) in a root-only file,
e.g. `/etc/serverforge/myaddon/addon.env`, rather than having them parse the config.

### addon.json

```json
{
  "name": "myaddon",
  "title": "My add-on",
  "description": "One or two sentences for the list in the app.",
  "icon": "bolt",
  "color": "#22C55E",
  "version": "1.0",
  "panel": {
    "status": "status",
    "logs": "logs",
    "actions": [
      {"id": "start", "label": "Start", "icon": "play_arrow", "when": ["stopped"]},
      {"id": "stop", "label": "Stop", "icon": "stop", "when": ["running"], "confirm": "Everyone is disconnected."},
      {"id": "say", "label": "Message everyone", "icon": "chat", "when": ["running"],
       "input": {"label": "Message", "pattern": "^[^\\x00-\\x1f]{1,200}$"}}
    ]
  }
}
```

- `status` (optional): the action the app runs to show the add-on's state. It prints JSON:
  `{"state": "running", "summary": "2 of 10 players online", "facts": [{"label": "Address", "value": "..."}]}`.
  The states `running`/`ok`, `starting`/`busy`, `error`/`failed` and `stopped` get their colours.
- `logs` (optional): an action whose output the app shows as the log.
- `actions`: the buttons. `id` is the file in `actions/` (letters, digits, `-`, `_`). `when` lists the
  states the button shows in (leave it out for always). `confirm` asks first, with that text. `input` asks
  for one line of text, which must match `pattern` (checked by the app and again by the gateway; no
  newlines, at most 1000 characters).
- `icon`: one of extension, sports_esports, play_arrow, stop, restart_alt, refresh, backup, restore, chat,
  person_add, person_remove, terminal, settings, download, upload, delete, bolt, cloud, storage, dns,
  public, lock, key, music_note, movie, photo, home, lightbulb, thermostat, videocam, smart_toy, code,
  build, send, save, speed, groups, shield.

New actions in addon.json show up in the app at once: no app update needed.

### actions/

Each action is an executable, run by the gateway as root, in the add-on's folder, with a clean
environment: `SF_ADDON` (the name), `SF_INPUT` (the input, already checked against the pattern),
`SF_CONFIG` (the config file) and `FORGE_DIR`. Nothing else, and no terminal. It has 5 minutes.

- Exit 0 and print the answer: JSON (shown as structured data where the app expects it, like `status`)
  or text (a short line becomes a message in the app, a longer text opens in a page).
- Exit non-zero and print the reason as the last line (stderr or stdout): the app shows it.
- Treat `SF_INPUT` as data: pass it as one argument (`"$SF_INPUT"`), never through `eval` or a shell
  string, and check it again if it matters.

Only the actions addon.json lists run, only for admins, and only once the add-on is in `MODULES`.
Every run is in the gateway's audit log (`sf-gateway audit`).

## Testing

Put a test in `tests/` like `tests/test_addons.sh`: run the module against a fake `docker` in a temp
dir and call the actions with a fake environment. `tests/run_all.sh` lints `addons/*/module.sh` and
`addons/*/actions/*` with shellcheck.
