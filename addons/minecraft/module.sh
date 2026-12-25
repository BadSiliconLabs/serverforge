#!/usr/bin/env bash
# minecraft: a Minecraft Java server in a container (vanilla, Paper, Fabric, Forge...), its world backed up, managed from the app.
# shellcheck shell=bash
#
# An add-on: this folder holds the module (this file), its panel in the app (addon.json) and what the
# panel's buttons run (actions/, through the gateway). Turn it on by adding "minecraft" to MODULES.
#
#   MINECRAFT_EULA=""            "yes" once you have read and accept Mojang's EULA (https://aka.ms/MinecraftEULA)
#   MINECRAFT_TYPE="VANILLA"     VANILLA, PAPER, PURPUR, FABRIC, QUILT, FORGE, NEOFORGE or SPIGOT
#   MINECRAFT_VERSION="LATEST"   a game version (1.21.4) or LATEST
#   MINECRAFT_MEMORY="2G"        the Java heap
#   MINECRAFT_BIND="lan"         where players connect: lan (your network) or 127.0.0.1. For friends over the
#                                internet, forward MINECRAFT_PORT on your router to this server
#   MINECRAFT_PORT="25565"
#   MINECRAFT_MOTD, MINECRAFT_MAX_PLAYERS, MINECRAFT_DIFFICULTY, MINECRAFT_MODE, MINECRAFT_ONLINE_MODE
#   MINECRAFT_WHITELIST="alice,bob"   only these players (empty: anyone with the address); MINECRAFT_OPS: operators
#   MINECRAFT_PVP="yes", MINECRAFT_VIEW_DISTANCE="10", MINECRAFT_SEED="" (for a new world)
#   MINECRAFT_MODRINTH="lithium,fabric-api"   mods or plugins from Modrinth (by their name there), for the
#                                types that load them (Paper/Purpur/Spigot: plugins; Fabric/Quilt/Forge/NeoForge: mods)
#   MINECRAFT_BACKUP_SCHEDULE="daily"   a backup of the world on this schedule (systemd calendar: daily, *-*-* 04:30,
#                                Mon..Fri 03:00 ...; "no" turns it off). MINECRAFT_RESTART_SCHEDULE="": a restart too
#   MINECRAFT_NOTIFY_JOINS="no"  a message (notify module: ntfy, Telegram, e-mail) when a player joins or leaves
#   MINECRAFT_DIR="/srv/minecraft"    data/ (the world, mods, settings) and backups/ (MINECRAFT_BACKUPS_KEEP of them)
# The world goes into the server's backups too (backup module). MINECRAFT_ROOT / MINECRAFT_DOCKER (tests).

module_minecraft() {
  cfg MINECRAFT_EULA ""
  cfg MINECRAFT_TYPE "VANILLA"
  cfg MINECRAFT_VERSION "LATEST"
  cfg MINECRAFT_MEMORY "2G"
  cfg MINECRAFT_BIND "lan"
  cfg MINECRAFT_PORT "25565"
  cfg MINECRAFT_MOTD "A serverforge Minecraft server"
  cfg MINECRAFT_MAX_PLAYERS "10"
  cfg MINECRAFT_DIFFICULTY "normal"
  cfg MINECRAFT_MODE "survival"
  cfg MINECRAFT_ONLINE_MODE "yes"
  cfg MINECRAFT_WHITELIST ""
  cfg MINECRAFT_OPS ""
  cfg MINECRAFT_PVP "yes"
  cfg MINECRAFT_VIEW_DISTANCE "10"
  cfg MINECRAFT_SEED ""
  cfg MINECRAFT_MODRINTH ""
  cfg MINECRAFT_BACKUP_SCHEDULE "daily"
  cfg MINECRAFT_RESTART_SCHEDULE ""
  cfg MINECRAFT_NOTIFY_JOINS "no"
  cfg MINECRAFT_DIR "/srv/minecraft"
  cfg MINECRAFT_BACKUPS_KEEP "7"
  cfg MINECRAFT_IMAGE "itzg/minecraft-server:2026.12.1"
  local R="${MINECRAFT_ROOT:-}" docker="${MINECRAFT_DOCKER:-docker}" etc

  # ---- checks first: nothing changes unless the whole config makes sense
  [[ "$MINECRAFT_EULA" == yes ]] || die "MINECRAFT_EULA: Minecraft servers need Mojang's EULA accepted (https://aka.ms/MinecraftEULA). Read it, then set MINECRAFT_EULA=\"yes\""
  [[ "$MINECRAFT_TYPE" =~ ^(VANILLA|PAPER|PURPUR|FABRIC|QUILT|FORGE|NEOFORGE|SPIGOT)$ ]] || die "MINECRAFT_TYPE: VANILLA, PAPER, PURPUR, FABRIC, QUILT, FORGE, NEOFORGE or SPIGOT (got '$MINECRAFT_TYPE')"
  [[ "$MINECRAFT_VERSION" =~ ^(LATEST|SNAPSHOT|[0-9]+\.[0-9]+(\.[0-9]+)?)$ ]] || die "MINECRAFT_VERSION: LATEST, SNAPSHOT or a version like 1.21.4 (got '$MINECRAFT_VERSION')"
  [[ "$MINECRAFT_MEMORY" =~ ^[0-9]+[MG]$ ]] || die "MINECRAFT_MEMORY: like 2G or 1536M (got '$MINECRAFT_MEMORY')"
  [[ "$MINECRAFT_PORT" =~ ^[0-9]+$ && "$MINECRAFT_PORT" -ge 1024 && "$MINECRAFT_PORT" -le 65535 ]] || die "MINECRAFT_PORT: 1024-65535 (got '$MINECRAFT_PORT')"
  local motd_re='^[][A-Za-z0-9 .,:!?()&+_/-]{0,80}$'
  [[ "$MINECRAFT_MOTD" =~ $motd_re ]] || die "MINECRAFT_MOTD: up to 80 letters, digits, spaces and simple punctuation (no quotes)"
  [[ "$MINECRAFT_MAX_PLAYERS" =~ ^[0-9]{1,3}$ && "$MINECRAFT_MAX_PLAYERS" -ge 1 ]] || die "MINECRAFT_MAX_PLAYERS: a number from 1"
  [[ "$MINECRAFT_DIFFICULTY" =~ ^(peaceful|easy|normal|hard)$ ]] || die "MINECRAFT_DIFFICULTY: peaceful, easy, normal or hard"
  [[ "$MINECRAFT_MODE" =~ ^(survival|creative|adventure|spectator)$ ]] || die "MINECRAFT_MODE: survival, creative, adventure or spectator"
  [[ "$MINECRAFT_ONLINE_MODE" =~ ^(yes|no)$ ]] || die "MINECRAFT_ONLINE_MODE: yes (players must own the game) or no"
  [[ "$MINECRAFT_PVP" =~ ^(yes|no)$ ]] || die "MINECRAFT_PVP: yes or no"
  [[ "$MINECRAFT_VIEW_DISTANCE" =~ ^[0-9]{1,2}$ && "$MINECRAFT_VIEW_DISTANCE" -ge 3 && "$MINECRAFT_VIEW_DISTANCE" -le 32 ]] || die "MINECRAFT_VIEW_DISTANCE: 3 to 32 chunks"
  [[ "$MINECRAFT_SEED" =~ ^-?[A-Za-z0-9_]{0,64}$ ]] || die "MINECRAFT_SEED: a number or a word (letters, digits, _)"
  local mod
  for mod in ${MINECRAFT_MODRINTH//,/ }; do
    [[ "$mod" =~ ^[a-z0-9][a-z0-9._-]{0,63}(:[A-Za-z0-9._-]{1,64})?$ ]] || die "MINECRAFT_MODRINTH: '$mod' is not a Modrinth project name (optionally :version)"
  done
  [[ -z "$MINECRAFT_MODRINTH" || "$MINECRAFT_TYPE" != VANILLA ]] || die "MINECRAFT_MODRINTH: vanilla Minecraft loads no mods or plugins; set MINECRAFT_TYPE to PAPER (plugins) or FABRIC (mods)..."
  local cal_re='^[A-Za-z0-9*:,./ -]{1,60}$' sched
  for sched in "$MINECRAFT_BACKUP_SCHEDULE" "$MINECRAFT_RESTART_SCHEDULE"; do
    [[ -z "$sched" || "$sched" == no || "$sched" =~ $cal_re ]] || die "MINECRAFT_BACKUP_SCHEDULE / MINECRAFT_RESTART_SCHEDULE: a systemd calendar (daily, *-*-* 04:30, Mon..Fri 03:00) or no"
    if [[ -n "$sched" && "$sched" != no ]] && have systemd-analyze && ! systemd-analyze calendar "$sched" >/dev/null 2>&1; then
      die "'$sched' is not a schedule systemd understands (see: systemd-analyze calendar '$sched')"
    fi
  done
  [[ "$MINECRAFT_NOTIFY_JOINS" =~ ^(yes|no)$ ]] || die "MINECRAFT_NOTIFY_JOINS: yes or no"
  local who
  for who in ${MINECRAFT_WHITELIST//,/ } ${MINECRAFT_OPS//,/ }; do
    [[ "$who" =~ ^[A-Za-z0-9_]{3,16}$ ]] || die "MINECRAFT_WHITELIST / MINECRAFT_OPS: '$who' is not a Minecraft player name"
  done
  [[ "$MINECRAFT_DIR" == /* && "$MINECRAFT_DIR" =~ ^[A-Za-z0-9/._-]+$ ]] || die "MINECRAFT_DIR: an absolute path without spaces or quotes"
  [[ "$MINECRAFT_BACKUPS_KEEP" =~ ^[0-9]{1,3}$ && "$MINECRAFT_BACKUPS_KEEP" -ge 1 ]] || die "MINECRAFT_BACKUPS_KEEP: a number from 1"
  [[ "$MINECRAFT_IMAGE" =~ ^[a-z0-9][a-z0-9._/:@-]*$ ]] || die "MINECRAFT_IMAGE: not an image name"
  local bind
  bind="$(publish_ip "$MINECRAFT_BIND")"
  have "$docker" || [[ "$DRY_RUN" == 1 ]] || die "Docker is needed: add docker to MODULES"

  # ---- folders, and what the app's actions need to know
  local dir="$R$MINECRAFT_DIR" uid="${MEDIA_PUID:-1000}" gid="${MEDIA_PGID:-1000}"
  etc="$R/etc/serverforge/minecraft"
  run install -d -m 0755 "$dir"
  run install -d -m 0750 -o "$uid" -g "$gid" "$dir/data"
  run install -d -m 0750 "$dir/backups"
  run install -d -m 0700 "$etc"
  write_file "$etc/addon.env" 0600 <<ENV
# managed by serverforge (minecraft): what the app's buttons use
MINECRAFT_DIR=$MINECRAFT_DIR
MINECRAFT_COMPOSE=$MINECRAFT_DIR/compose.yaml
MINECRAFT_CONTAINER=sf-minecraft
MINECRAFT_ADDRESS=$bind:$MINECRAFT_PORT
MINECRAFT_TYPE=$MINECRAFT_TYPE
MINECRAFT_VERSION=$MINECRAFT_VERSION
MINECRAFT_BACKUPS_KEEP=$MINECRAFT_BACKUPS_KEEP
ENV

  local wl=""
  [[ -n "$MINECRAFT_WHITELIST" ]] && wl="      WHITELIST: \"$MINECRAFT_WHITELIST\"
      ENFORCE_WHITELIST: \"TRUE\"
"
  write_file "$dir/compose.yaml" 0644 <<YAML
# managed by serverforge (minecraft). Change MINECRAFT_* in the config and run again.
name: minecraft
services:
  minecraft:
    image: $MINECRAFT_IMAGE
    container_name: sf-minecraft
    restart: unless-stopped
    stop_grace_period: 60s
    tty: true
    stdin_open: true
    ports: ["$bind:$MINECRAFT_PORT:25565"]
    environment:
      EULA: "TRUE"
      TYPE: "$MINECRAFT_TYPE"
      VERSION: "$MINECRAFT_VERSION"
      MEMORY: "$MINECRAFT_MEMORY"
      UID: "$uid"
      GID: "$gid"
      TZ: "${TIMEZONE:-UTC}"
      MOTD: "$MINECRAFT_MOTD"
      MAX_PLAYERS: "$MINECRAFT_MAX_PLAYERS"
      DIFFICULTY: "$MINECRAFT_DIFFICULTY"
      MODE: "$MINECRAFT_MODE"
      ONLINE_MODE: "$([[ "$MINECRAFT_ONLINE_MODE" == yes ]] && echo TRUE || echo FALSE)"
      OPS: "$MINECRAFT_OPS"
      PVP: "$([[ "$MINECRAFT_PVP" == yes ]] && echo TRUE || echo FALSE)"
      VIEW_DISTANCE: "$MINECRAFT_VIEW_DISTANCE"
      SEED: "$MINECRAFT_SEED"
      MODRINTH_PROJECTS: "$MINECRAFT_MODRINTH"
${wl}    volumes:
      - "$MINECRAFT_DIR/data:/data"
YAML

  backup_paths minecraft "$MINECRAFT_DIR/data"
  backup_excludes minecraft "$MINECRAFT_DIR/data/logs" "$MINECRAFT_DIR/data/cache"

  _minecraft_units "$R" "$docker"

  if [[ "$DRY_RUN" == 1 ]]; then
    log "[dry-run] would run: docker compose -f $MINECRAFT_DIR/compose.yaml up -d ($MINECRAFT_TYPE $MINECRAFT_VERSION on $bind:$MINECRAFT_PORT)"
    return 0
  fi
  "$docker" compose -f "$dir/compose.yaml" config -q || { warn "the generated compose file is not valid: $dir/compose.yaml"; return 1; }
  "$docker" compose -f "$dir/compose.yaml" up -d --remove-orphans
  ok "Minecraft ($MINECRAFT_TYPE $MINECRAFT_VERSION) starting on $bind:$MINECRAFT_PORT; the first start downloads the game and makes the world (a few minutes)"
  return 0
}

# the schedules (backup, restart) and the join messages, as systemd units that run this add-on's actions
_minecraft_units() {
  local R="$1" docker="$2" sd="${1}/etc/systemd/system" here changed=0 kind sched
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  for kind in backup restart; do
    if [[ "$kind" == backup ]]; then sched="$MINECRAFT_BACKUP_SCHEDULE"; else sched="$MINECRAFT_RESTART_SCHEDULE"; fi
    if [[ -n "$sched" && "$sched" != no ]]; then
      write_file "$sd/sf-minecraft-$kind.service" 0644 <<UNIT
# managed by serverforge (minecraft)
[Unit]
Description=Minecraft: $kind on schedule

[Service]
Type=oneshot
ExecStart=$here/actions/$kind
UNIT
      [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
      write_file "$sd/sf-minecraft-$kind.timer" 0644 <<UNIT
# managed by serverforge (minecraft)
[Unit]
Description=Minecraft: $kind ($sched)

[Timer]
OnCalendar=$sched
Persistent=true
RandomizedDelaySec=2min

[Install]
WantedBy=timers.target
UNIT
      [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
      [[ -n "$R" ]] || { [[ $changed -eq 1 ]] && run systemctl daemon-reload; run systemctl enable --now --quiet "sf-minecraft-$kind.timer"; }
    elif [[ -e "$sd/sf-minecraft-$kind.timer" ]]; then
      [[ -n "$R" ]] || run systemctl disable --now --quiet "sf-minecraft-$kind.timer" || true
      run rm -f "$sd/sf-minecraft-$kind.timer" "$sd/sf-minecraft-$kind.service"
    fi
  done
  if [[ "$MINECRAFT_NOTIFY_JOINS" == yes ]]; then
    [[ -x "$R/usr/local/sbin/sf-notify" ]] || warn "MINECRAFT_NOTIFY_JOINS: the notify module is not set up, so the messages go nowhere yet"
    write_file "$sd/sf-minecraft-joins.service" 0644 <<UNIT
# managed by serverforge (minecraft)
[Unit]
Description=Minecraft: a message when a player joins or leaves
After=docker.service

[Service]
ExecStart=$here/actions/joins-watch
Restart=always
RestartSec=20

[Install]
WantedBy=multi-user.target
UNIT
    if [[ -z "$R" ]]; then
      [[ "$FILE_CHANGED" -eq 1 ]] && run systemctl daemon-reload
      run systemctl enable --now --quiet sf-minecraft-joins.service
      [[ "$FILE_CHANGED" -eq 1 ]] && run systemctl restart sf-minecraft-joins.service
    fi
  elif [[ -e "$sd/sf-minecraft-joins.service" ]]; then
    [[ -n "$R" ]] || run systemctl disable --now --quiet sf-minecraft-joins.service || true
    run rm -f "$sd/sf-minecraft-joins.service"
  fi
  return 0
}

steps_minecraft() {
  local where="${MINECRAFT_BIND:-lan}"
  [[ "$where" == lan ]] && where="$(server_ip 2>/dev/null || echo this-server)"
  step_note "Minecraft" <<STEPS
  - Players join at $where:${MINECRAFT_PORT:-25565} (Multiplayer > Add Server).
  - Friends outside your home: forward TCP ${MINECRAFT_PORT:-25565} on your router to this server, and keep
    MINECRAFT_WHITELIST set, or anyone who finds the address can join.
  - The app (Apps > Add-ons > Minecraft) starts and stops it, messages the players, runs console commands,
    backs up the world and shows the log.
STEPS
}

# setup.sh --remove minecraft: the container and the compose file go; the world and its backups stay
remove_minecraft() { return 0; }
