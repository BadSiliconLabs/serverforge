#!/usr/bin/env bash
# plugins: the services' plugins in one place (Jellyfin, Navidrome, Nextcloud, CrowdSec, qBittorrent search): installed from the config and /etc/serverforge/plugins, with their settings; managed from the app too.
# shellcheck shell=bash
#
#   NAVIDROME_PLUGINS="https://.../coverartarchive.ndp#sha256=3b0e..."   .ndp files, each with its SHA-256
#                         (sf-plugins inspect navidrome URL shows it, with the plugin's author and permissions)
#   QBIT_SEARCH_PLUGINS="https://.../eztv.py"   qBittorrent search plugins
#   CROWDSEC_HUB="collections/crowdsecurity/nginx"   CrowdSec hub items (collections, parsers, scenarios...)
#   Jellyfin plugins: JELLYFIN_PLUGINS / JELLYFIN_PLUGIN_REPOS (medialink); Nextcloud apps: CLOUD_APPS (cloud).
#
# Your own setups, never rewritten (and kept by the backup):
#   /etc/serverforge/plugins/<service>/plugins.list      more plugins, one per line (the app adds to it)
#   /etc/serverforge/plugins/<service>/config/<id>.json  a plugin's settings, set on every run
# A run installs and configures; it never removes a plugin (sf-plugins remove, or the app, does).
# PLUGINS_ROOT (tests) prefixes what it writes; PLUGINS_PY the python that runs sf-plugins.

module_plugins() {
  cfg NAVIDROME_PLUGINS ""
  cfg QBIT_SEARCH_PLUGINS ""
  cfg CROWDSEC_HUB ""
  cfg JELLYFIN_THEME ""
  local R="${PLUGINS_ROOT:-}" etc i py="${PLUGINS_PY:-python3}"
  etc="$R/etc/serverforge/plugins"
  for i in $NAVIDROME_PLUGINS; do
    [[ "$i" =~ ^https://[^[:space:]#]+#sha256=[0-9a-f]{64}$ ]] \
      || die "NAVIDROME_PLUGINS: '$i' is not https://...ndp#sha256=<64 hex> (sf-plugins inspect navidrome URL shows the SHA-256)"
  done
  for i in $QBIT_SEARCH_PLUGINS; do
    [[ "$i" =~ ^https://[^[:space:]]+\.py$ ]] || die "QBIT_SEARCH_PLUGINS: '$i' is not an https:// address of a .py file"
  done
  [[ -z "$JELLYFIN_THEME" || "$JELLYFIN_THEME" =~ ^(none|[a-z0-9-]+|https://[^[:space:]]+\.css[[:space:]]+[0-9a-f]{64})$ ]] \
    || die "JELLYFIN_THEME: '$JELLYFIN_THEME' is not none, a theme id (sf-plugins themes jellyfin) or \"https://....css SHA256\""
  for i in $CROWDSEC_HUB; do
    [[ "$i" =~ ^(collections|parsers|scenarios|postoverflows|contexts|appsec-configs|appsec-rules)/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
      || die "CROWDSEC_HUB: '$i' is not TYPE/AUTHOR/NAME (e.g. collections/crowdsecurity/nginx)"
  done

  write_file "$R/usr/local/sbin/sf-plugins" 0755 <"$FORGE_DIR/plugins/sf-plugins"
  # Jellyfin's themes: the catalog (each pinned to its SHA-256) and Forge, serverforge's own
  [[ -d "$R/usr/local/share/serverforge/jellyfin-themes" ]] || run install -d -m 0755 "$R/usr/local/share/serverforge/jellyfin-themes"
  for i in catalog.json forge.css forge-font.css; do
    write_file "$R/usr/local/share/serverforge/jellyfin-themes/$i" 0644 <"$FORGE_DIR/plugins/jellyfin-themes/$i"
  done
  [[ -d "$etc" ]] || run install -d -m 0700 "$etc"
  write_file "$etc/README" 0644 <<'EOF'
# managed by serverforge (plugins): this README only. Everything else here is yours and never rewritten.
#
# <service>/plugins.list      plugins installed by every serverforge run, one per line:
#                             jellyfin: a catalog name     navidrome: URL SHA256 [ID]
#                             nextcloud: an app id         crowdsec: TYPE/AUTHOR/NAME   qbittorrent: URL
# <service>/config/<id>.json  the plugin's settings (a JSON object), set on every run. Jellyfin and
#                             Nextcloud: only the keys given change. Navidrome: {"config": {...},
#                             "allowed_hosts": "a.org,b.net", "users": "...", "all_libraries": true, ...}
# Services: jellyfin navidrome nextcloud crowdsec qbittorrent. See: sf-plugins --help
EOF

  local cfgpath; cfgpath="$(readlink -f "${CONFIG_FILE:-$FORGE_DIR/config.env}" 2>/dev/null || echo "${CONFIG_FILE:-}")"
  if [[ "$DRY_RUN" == 1 ]]; then
    log "[dry-run] would install what the config and $etc ask for:${NAVIDROME_PLUGINS:+ navidrome: $NAVIDROME_PLUGINS}${QBIT_SEARCH_PLUGINS:+ qbittorrent: $QBIT_SEARCH_PLUGINS}${CROWDSEC_HUB:+ crowdsec: $CROWDSEC_HUB}"
    return 0
  fi

  local out rc=0
  out="$(NAVIDROME_PLUGINS="$NAVIDROME_PLUGINS" QBIT_SEARCH_PLUGINS="$QBIT_SEARCH_PLUGINS" CROWDSEC_HUB="$CROWDSEC_HUB" \
         SF_PLUGINS_ETC="$etc" "$py" "$R/usr/local/sbin/sf-plugins" apply ${cfgpath:+--config "$cfgpath"} 2>&1)" || rc=$?
  if ! jq -e . >/dev/null 2>&1 <<<"$out"; then
    warn "plugins: sf-plugins failed: $(tail -1 <<<"$out")"; return 1
  fi
  jq -r 'to_entries[] | select(.value | type == "object") | .key as $s | .value
         | ((.installed // [])[] | "\($s): \(.) installed"), ((.configured // [])[] | "\($s): settings of \(.) set"),
           (if .restarted then "\($s): restarted for its new plugins" else empty end)' <<<"$out" | while IFS= read -r l; do log "$l"; done
  jq -r 'to_entries[] | select(.value | type == "object") | .key as $s | (.value.failed // [])[] | "\($s): \(.)"' <<<"$out" \
    | while IFS= read -r l; do warn "plugins: $l"; done
  backup_paths plugins "$etc"
  if [[ $rc -ne 0 ]] || [[ "$(jq -r '.ok' <<<"$out")" != true ]]; then return 1; fi
  ok "plugins as asked (see: sf-plugins list SERVICE)"
  return 0
}

# setup.sh --remove plugins: sf-plugins goes with the manifest; the plugins themselves and your files stay
remove_plugins() { return 0; }
