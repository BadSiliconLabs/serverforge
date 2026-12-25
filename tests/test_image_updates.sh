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

echo "== --apply (DOCKER_AUTO_UPDATE)"
printf '#!/bin/sh\necho "$*" >>"%s/upd.log"\necho "sf-app-update: $1 did not come up on the new image: it runs the old one again"\nexit 6\n' "$T" >"$T/app-update"
chmod +x "$T/app-update"; rm -f "$T/note.log"
SF_DOCKER="$T/docker" SF_NOTIFY_BIN="$T/notify" SF_APP_UPDATE="$T/app-update" "$HERE/docker/sf-image-updates" --apply >/dev/null
[[ "$(cat "$T/upd.log")" == media-sonarr-1 ]] && ok "only the app with a newer image is updated" || bad "updated: $(cat "$T/upd.log")"
grep -q "kept on the old version" "$T/note.log" && grep -q "media-sonarr-1 did not come up" "$T/note.log" && ok "one that went back: you are told why" || bad "apply note: $(cat "$T/note.log")"

echo "== sf-app-update by hand"
mkdir -p "$T/c"; printf '# managed by serverforge\n' >"$T/c/media.yml"
cat >"$T/d2" <<EOS
#!/usr/bin/env bash
echo "\$*" >>"$T/d2.log"
case "\$1 \$2" in
  "inspect -f") case "\$3" in *compose.project*) [ "\$4" = nope ] && exit 1; printf 'sha256:old\tlscr.io/x/sonarr:latest\tmedia\tsonarr\t%s\n' "$T/c/media.yml" ;;
                *) echo "running 0" ;; esac ;;
  "image inspect") echo sha256:new ;;
esac
exit 0
EOS
chmod +x "$T/d2"
out="$(SF_DOCKER="$T/d2" SF_UPDATE_SETTLE=0 "$HERE/docker/sf-app-update" media-sonarr-1)"; rc=$?
[[ $rc -eq 0 && "$out" == *"now runs the new lscr.io/x/sonarr:latest"* ]] && grep -qx "compose -p media -f $T/c/media.yml up -d --no-deps sonarr" "$T/d2.log" \
  && ok "updated, with its compose project (a container without a health check: running and staying up)" || bad "by hand: $rc $out"
set +e; SF_DOCKER="$T/d2" "$HERE/docker/sf-app-update" nope >/dev/null; r1=$?; SF_DOCKER="$T/d2" "$HERE/docker/sf-app-update" '-rf' >/dev/null 2>&1; r2=$?; set -e
[[ $r1 -eq 4 && $r2 -eq 2 ]] && ok "no such container: 4; an option-looking name: usage" || bad "exit codes $r1 $r2"

[[ $fail -eq 0 ]] && echo "IMAGE UPDATE TESTS PASSED" || { echo "IMAGE UPDATE TESTS FAILED"; exit 1; }
