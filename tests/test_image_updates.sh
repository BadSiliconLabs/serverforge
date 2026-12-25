#!/usr/bin/env bash
# docker/sf-image-updates with a stub docker: only serverforge's compose projects are pulled, nothing is
# recreated, apps whose running image is older than the downloaded one are reported (and only those).
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
printf '# managed by serverforge. Edit MEDIA_SERVICES ...\nname: media\n' >"$T/media.yaml"
printf 'name: mine\n' >"$T/mine.yaml"
cat >"$T/docker" <<EOS
#!/usr/bin/env bash
echo "\$*" >>"$T/calls.log"
case "\$*" in
  "ps -a --format"*) printf '%s\n' "$T/media.yaml" "$T/media.yaml" "$T/mine.yaml" ;;
  "ps -a --filter"*) printf '%s\n' media-sonarr-1 media-radarr-1 mine-app-1 ;;
  "inspect -f"*) case "\${@: -1}" in
      media-sonarr-1) echo "/media-sonarr-1 lscr.io/linuxserver/sonarr:latest sha256:old $T/media.yaml" ;;
      media-radarr-1) echo "/media-radarr-1 lscr.io/linuxserver/radarr:latest sha256:same $T/media.yaml" ;;
      mine-app-1) echo "/mine-app-1 me/app:1 sha256:old $T/mine.yaml" ;; esac ;;
  "image inspect -f"*) case "\${@: -1}" in lscr.io/linuxserver/sonarr:latest) echo sha256:new ;; lscr.io/linuxserver/radarr:latest) echo sha256:same ;; *) echo sha256:x ;; esac ;;
esac
EOS
printf '#!/bin/sh\n{ echo "$2"; cat; } >"%s/note.log"\n' "$T" >"$T/notify"
chmod +x "$T/docker" "$T/notify"
out="$(SF_DOCKER="$T/docker" SF_NOTIFY_BIN="$T/notify" "$HERE/docker/sf-image-updates")"
grep -q "compose -f $T/media.yaml pull --quiet" "$T/calls.log" && [[ "$(grep -c 'compose -f' "$T/calls.log")" == 1 ]] && ok "only serverforge's project is pulled, once" || bad "pulls: $(grep compose "$T/calls.log")"
! grep -qE 'compose .* up|restart|rm ' "$T/calls.log" && ok "nothing recreated or restarted" || bad "something was restarted"
grep -q "media-sonarr-1 (lscr.io/linuxserver/sonarr:latest)" <<<"$out" && ! grep -q radarr <<<"$out" && ! grep -q mine-app <<<"$out" && ok "only the app with a newer image is reported" || bad "report: $out"
first_pull="$(grep -n 'compose -f' "$T/calls.log" | cut -d: -f1)"; keep_sonarr="$(grep -nx 'tag sha256:old serverforge-rollback/media-sonarr-1:previous' "$T/calls.log" | cut -d: -f1)"
[[ -n "$keep_sonarr" && "$keep_sonarr" -lt "$first_pull" ]] && grep -qx 'rmi serverforge-rollback/media-radarr-1:previous' "$T/calls.log" \
  && ! grep -q 'serverforge-rollback/media-sonarr-1:previous$' < <(grep rmi "$T/calls.log") && ! grep -q 'mine-app' < <(grep -E '^(tag|rmi)' "$T/calls.log") \
  && ok "the image each app runs is kept (before the pull) to go back to; dropped when nothing is newer; yours untouched" || bad "rollback tags: $(grep -E '^(tag|rmi)' "$T/calls.log")"
grep -q "1 app update(s) ready" "$T/note.log" && grep -q "nothing was restarted" "$T/note.log" && ok "you are told, low priority" || bad "notification: $(cat "$T/note.log" 2>/dev/null)"
[[ $fail -eq 0 ]] && echo "IMAGE UPDATE TESTS PASSED" || { echo "IMAGE UPDATE TESTS FAILED"; exit 1; }
