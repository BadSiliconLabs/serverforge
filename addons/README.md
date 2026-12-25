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

The panel: tabs of blocks, and the actions they use. `addons/minecraft/addon.json` uses all of it.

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
    "tabs": [
      {"title": "Overview", "icon": "speed", "blocks": [
        {"type": "status"},
        {"type": "actions", "title": "Server", "actions": ["start", "stop"]}
      ]},
      {"title": "Users", "icon": "groups", "blocks": [
        {"type": "list", "title": "Users", "source": "users", "add": "add-user", "item_actions": ["remove-user"], "refresh": 10}
      ]},
      {"title": "Console", "icon": "terminal", "blocks": [{"type": "console", "action": "run", "log": "logs"}]},
      {"title": "Settings", "icon": "settings", "blocks": [
        {"type": "settings", "note": "Applied by serverforge after you review the change.", "settings": [
          {"key": "MYADDON_PORT", "label": "Port", "type": "number", "default": "8080", "min": 1024, "max": 65535}
        ]}
      ]}
    ],
    "actions": [
      {"id": "start", "label": "Start", "icon": "play_arrow", "when": ["stopped"]},
      {"id": "stop", "label": "Stop", "icon": "stop", "when": ["running"], "confirm": "Everyone is disconnected."},
      {"id": "add-user", "label": "Add a user", "icon": "person_add", "input": {"type": "text", "label": "Name", "pattern": "^[a-z]{1,16}$"}},
      {"id": "remove-user", "label": "Remove", "icon": "person_remove", "input": {"type": "text", "label": "Name", "pattern": "^[a-z]{1,16}$"}},
      {"id": "mode", "label": "Mode", "icon": "settings", "input": {"type": "choice", "label": "Pick one", "options": [{"value": "fast", "label": "Fast"}, "safe"]}},
      {"id": "run", "label": "Command", "icon": "terminal", "input": {"type": "text", "label": "Command", "pattern": "^[^\\x00-\\x1f]{1,200}$"}}
    ]
  }
}
```

- `status` (optional): the action that tells the panel the add-on's state. It prints JSON:
  `{"state": "running", "summary": "2 of 10 players online", "facts": [{"label": "Address", "value": "..."}]}`.
  The states `running`/`ok`, `starting`/`busy`, `error`/`failed` and `stopped` get their colours.
- `logs` (optional): an action whose output is the log.
- `tabs` (optional; without them the app shows one tab with the status, every action and the log). Blocks:
  - `status`: the status card.
  - `actions`: a group of buttons (`title`, `actions`: ids).
  - `list`: items from a `source` action, which prints
    `{"items": [{"id": "alice", "title": "alice", "subtitle": "operator", "state": "true"}], "empty": "...", "note": "..."}`.
    `item_actions` are offered for each item (the item's `id` is their input); `add` puts a button on the
    list; `toggle` (`{"on": id, "off": id, "state_on": "true"}`) shows a switch for items whose `state` is
    true or false; `refresh` reloads it every so many seconds.
  - `console`: the log (`log`, refreshed every few seconds) and a line that runs `action` with what you type.
  - `log`: a button that opens the log.
  - `settings`: settings of serverforge's config (the ones your module reads with `cfg`). The app shows
    their values and edits them; the change goes through the same review (a dry run) as any config change,
    then serverforge runs. Types: `choice` (`options`), `toggle` (yes/no), `number` (`min`, `max`), `text`
    (`pattern`); `help` explains one.
- `actions`: what can run. `id` is the file in `actions/` (letters, digits, `-`, `_`). `when` lists the
  states it is offered in (leave it out for always). `confirm` asks first, with that text. `input` is
  `{"type": "text", "pattern": ...}` (one line matching the pattern) or `{"type": "choice", "options": [...]}`
  (one of the values); the app asks for it, and the gateway checks it again (no newlines, 1000 characters at most).
- `icon` (the add-on's, a tab's, an action's): one of extension, sports_esports, play_arrow, stop,
  restart_alt, refresh, backup, restore, chat, person_add, person_remove, terminal, settings, download,
  upload, delete, bolt, cloud, storage, dns, public, lock, key, music_note, movie, photo, home, lightbulb,
  thermostat, videocam, smart_toy, code, build, send, save, speed, groups, shield.

New tabs, lists and actions in addon.json show up in the app at once: no app update needed. Source
actions, `status` and `logs` run without input; every other action must be in `actions`.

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
