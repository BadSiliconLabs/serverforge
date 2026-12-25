# Updates with rollback

serverforge's apps (the containers of its compose projects) follow their image tags, mostly
`:latest`. Updating them is three steps, and the third one never leaves an app broken.

1. **Every week** `sf-image-updates` (docker module, `DOCKER_UPDATE_CHECK="yes"`) downloads the newer
   images of serverforge's apps (only compose projects whose file says "managed by serverforge") and
   restarts nothing. Before it pulls, it keeps the image each app runs under a name of its own,
   `serverforge-rollback/<container>:previous` (dropped again when nothing newer came). It tells you
   which apps can be updated (`notify`), and `setup.sh --status` shows `update_ready` per container.
2. **You update** an app: from the app (its page > *Update to the newer image*), from a shell
   (`sudo sf-app-update media-jellyfin-1`), or through the MCP server (`app_update_preview`, then
   `app_update`).
3. **`sf-app-update` checks it.** The container is recreated with its own compose project and file
   (`docker compose up -d --no-deps <service>`). It must be running (and healthy, if it has a health
   check) within 90 seconds, longer when its health check needs longer (its start period plus two
   intervals), and still running, without having restarted, 8 seconds later. If not, the old image gets
   its name back and the app is recreated on it; you are told, with the new container's last log lines.

## Unattended

`DOCKER_AUTO_UPDATE="yes"` makes the weekly check do step 2 itself, for every app it found a newer
image for, and tell you what was updated and what went back to its old version (default: off).

## Exit codes and answers

`sf-app-update [--json] CONTAINER`:

| Exit | `result` | Meaning |
|---|---|---|
| 0 | `updated` | it runs the new image |
| 3 | `current` | nothing newer is downloaded |
| 4 | `not_found` / `not_managed` | no such container, or not one of serverforge's apps (update it by hand) |
| 5 | `no_way_back` | the image it runs cannot be found any more: not updated (re-run its module instead) |
| 6 | `rolled_back` | the new image did not come up; the old one runs again (`log` says why) |
| 7 | `rollback_failed` | neither came up: look at it on the server (the old image is kept as `serverforge-rollback/...`) |

## Why the extra name

With Docker's containerd image store (the default in current Docker), an image whose tag moves to
another image is deleted at once, even while a container still runs it. Without the
`serverforge-rollback/...` name there would be nothing to go back to; `sf-app-update` refuses an update
with no way back rather than risk it.

## From the app's gateway

`POST /api/v1/containers/<name>/update` starts an update in the background and `GET` on the same path
says how it is going (a health check can take minutes, longer than a phone or a tunnel waits); admins
only, audited. The app asks every few seconds and shows the result, or why it went back.
