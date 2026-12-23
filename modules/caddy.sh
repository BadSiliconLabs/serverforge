#!/usr/bin/env bash
# caddy: reverse proxy with automatic HTTPS (official Cloudsmith repo on Debian family).
# shellcheck shell=bash

module_caddy() {
  cfg CADDY_EMAIL ""

  if ! have caddy; then
    if is_debian_family; then
      pkg_install ca-certificates curl gnupg
      if [[ ! -s /usr/share/keyrings/caddy-stable-archive-keyring.gpg ]]; then
        if [[ "$DRY_RUN" == "1" ]]; then
          log "[dry-run] would fetch the Caddy signing key"
        else
          curl -fsSL 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
            | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
        fi
      fi
      write_file /etc/apt/sources.list.d/caddy-stable.list 0644 <<'EOF'
deb [signed-by=/usr/share/keyrings/caddy-stable-archive-keyring.gpg] https://dl.cloudsmith.io/public/caddy/stable/deb/debian any-version main
EOF
      _APT_UPDATED=1
      pkg_install caddy
    elif is_rhel_family; then
      run "$PKG" -y -q install 'dnf-command(copr)' || true
      run "$PKG" -y -q copr enable @caddy/caddy
      pkg_install caddy
    else
      pkg_install caddy
    fi
  fi

  if [[ -n "$CADDY_EMAIL" && ! "$CADDY_EMAIL" =~ ^[^[:space:]{}@]+@[^[:space:]{}@]+$ ]]; then
    die "CADDY_EMAIL '$CADDY_EMAIL' does not look like an email address"
  fi
  local global=""
  [[ -n "$CADDY_EMAIL" ]] && global="{
	email $CADDY_EMAIL
}
"

  run install -d -m 0755 /etc/caddy/conf.d

  # Only create a starter Caddyfile if none is managed yet, so user edits survive re-runs.
  # The new file is validated before it replaces the current one.
  FILE_CHANGED=0
  local check=(true)
  have caddy && check=(caddy validate --adapter caddyfile --config {})
  if [[ ! -f /etc/caddy/Caddyfile ]] || grep -q "managed by serverforge" /etc/caddy/Caddyfile 2>/dev/null; then
    write_file_checked /etc/caddy/Caddyfile 0644 "${check[@]}" <<EOF
# managed by serverforge (remove this line to take over manually)
${global}
# Example site blocks - replace with your own domains:
#
# jellyfin.example.com {
#     reverse_proxy 127.0.0.1:8096
# }
#
# app.example.com {
#     encode zstd gzip
#     reverse_proxy 127.0.0.1:3000
# }

# Catch-all on :80 so the service is healthy before any domain is configured
:80 {
	respond "serverforge: caddy is running" 200
}

# site snippets dropped in by other serverforge modules (e.g. the dashboard)
import /etc/caddy/conf.d/*.caddy
EOF
  else
    log "existing unmanaged Caddyfile found; leaving it alone"
  fi

  svc_enable_now caddy
  if [[ "$FILE_CHANGED" -eq 1 && "$DRY_RUN" != "1" ]]; then
    svc_reload caddy
  fi
  return 0
}
