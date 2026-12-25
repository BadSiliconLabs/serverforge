#!/usr/bin/env bash
# design/tokens.json, the look the dashboard and the app share: the dashboard's token block is generated from it
# (tools/tokens.py), the contrast holds in both themes, and the dashboard uses tokens rather than its own colours.
set -Eeuo pipefail
PY_="${SF_TEST_PY:-python3}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

python3 "$HERE/tools/tokens.py" --check >"$T/out" 2>&1 && ok "dashboard/static/style.css has the tokens of design/tokens.json; contrast at least 4.5:1 in both themes" || bad "tokens: $(cat "$T/out")"
python3 "$HERE/tools/tokens.py" --check --dart "$T/tokens.dart" >/dev/null 2>&1 && bad "a missing app tokens file passed the check" || ok "the check catches an app tokens file that is out of date"
cp "$HERE/dashboard/static/style.css" "$T/style.css"
if python3 - "$T/style.css" "$HERE" >"$T/css.out" 2>&1 <<'PY'
import re, sys
css = open(sys.argv[1]).read()
body = css[css.index("/* end of tokens */"):]
# hex colours outside the token block: only white/black and shadow tints may stay
left = sorted(set(c.lower() for c in re.findall(r"#[0-9a-fA-F]{3,6}\b", body)) - {"#fff", "#000", "#ffffff", "#000000"})
if left:
    sys.exit("colours outside the tokens: " + " ".join(left))
used = set(re.findall(r"var\(--([a-z0-9-]+)", css)); defined = set(re.findall(r"--([a-z0-9-]+):", css))
missing = sorted(used - defined)
if missing:
    sys.exit("var(--x) with no such token: " + " ".join(missing))
PY
then ok "the stylesheet uses the tokens only, and every token it uses exists"; else bad "stylesheet: $(cat "$T/css.out")"; fi
dart="$(python3 -c 'import importlib.util,json,sys; s=importlib.util.spec_from_file_location("t",sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.dart(json.load(open(sys.argv[2]))))' "$HERE/tools/tokens.py" "$HERE/design/tokens.json")"
grep -q "static const accent = Color(0xFFFF8A3D);" <<<"$dart" && grep -q "static const dark = ForgeColors(" <<<"$dart" && grep -q "'jellyfin': Color(0xFF8E5CF6)," <<<"$dart" \
  && ok "the app's tokens (Dart): both themes, one by one for const use, the app colours" || bad "dart: $(head -20 <<<"$dart")"

if "$PY_" - "$HERE" >"$T/jf.out" 2>&1 <<'PY'
import base64, os, re, sys
d = os.path.join(sys.argv[1], "plugins", "jellyfin-themes")
font = open(os.path.join(d, "forge-font.css")).read()
b = base64.b64decode(re.search(r"base64,([A-Za-z0-9+/=]+)\)", font).group(1))
assert b[:4] == b"wOF2", "the inlined font is not a WOFF2"
css = open(os.path.join(d, "forge.css")).read() + font
out = re.findall(r"url\(\s*['\"]?https?://", css) + re.findall(r"@import", css)
assert not out, f"Forge loads from outside: {out}"
assert "--sf-accent:" in css and "ANVIL_URI" not in css
PY
then ok "Jellyfin's Forge: its font inlined (a real WOFF2), nothing from outside, the tokens in"; else bad "forge for Jellyfin: $(cat "$T/jf.out")"; fi
[[ $fail -eq 0 ]] && echo "DESIGN TESTS PASSED" || { echo "DESIGN TESTS FAILED"; exit 1; }
