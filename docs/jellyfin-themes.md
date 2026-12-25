# Jellyfin themes

Jellyfin's web pages can wear a theme: CSS that every page loads (Jellyfin's *Custom CSS*, under
Dashboard > Branding). The plugins module manages it, from the config, the shell, the app or the MCP
server, and keeps the choice across runs and rebuilds.

| Theme | From | Loads from outside |
|---|---|---|
| **Forge** | serverforge (`plugins/jellyfin-themes/forge.css`) | nothing |
| ElegantFin | lscambo13, pinned to v26.09.05 | fonts.googleapis.com / fonts.gstatic.com (the Inter font) |
| Finimalism | tedhinklater, pinned to v10.11 (made for Jellyfin 10.11) | fonts.googleapis.com, i.ibb.co (small logos) |
| none | Jellyfin's own look | nothing |

## Forge

serverforge's own look, the same as the app and the dashboard (see [the design tokens](design.md)): warm
charcoal with an ember glow, Space Grotesk headings (a Latin subset inlined in `forge-font.css`, so
nothing is fetched), a seamless frosted header and menu, cards that lift with an ember ring and glow,
section titles with an ember bar, title pages with the backdrop fading into the page, a wide ember Play
button and frosted round buttons, genre and tag chips, the player with gradients and an ember seek bar,
a sign-in page with the anvil and a frosted card, ember focus rings for TV remotes, and less motion
for people who ask their system for it (`prefers-reduced-motion`).

Its colours come from `design/tokens.json`: `tools/tokens.py` fills its token block (`--sf-*`, the dark
theme), and `tests/test_design.sh` checks it is up to date, its font is a real WOFF2 and it loads
nothing from outside.

## Choosing one

```bash
sudo sf-plugins themes jellyfin                       # the catalog, which one is on, your own CSS
sudo sf-plugins theme jellyfin forge --record         # apply it, and keep it for every run
sudo sf-plugins theme jellyfin elegantfin --check     # only show: source, SHA-256, what it loads from outside
sudo sf-plugins theme jellyfin none --record          # Jellyfin's own look again
sudo sf-plugins theme jellyfin https://example.org/my.css --check            # a theme of your own: its SHA-256
sudo sf-plugins theme jellyfin https://example.org/my.css --sha256 HEX --record
```

Or in the config: `JELLYFIN_THEME="forge"` (or `elegantfin`, `finimalism`, `none`,
`"https://....css SHA256"`; empty leaves Jellyfin's Custom CSS alone). A theme chosen from the app or
with `--record` (`/etc/serverforge/plugins/jellyfin/theme`) wins over the config. In the app: Server >
Plugins > Jellyfin theme. MCP: `jellyfin_themes`, then `plugins_preview` / `plugins_change` with
`action=theme`.

## What is safe about it

- **Pinned.** A community theme is downloaded from a fixed release and must match its SHA-256, or
  nothing is applied. A theme from your own address needs its SHA-256 too.
- **Only the pinned bytes run.** A theme's `@import` of other style sheets is dropped (they could
  change at any time, and some themes import from a moving `main` branch); a font's `@import` stays
  and is listed with what the theme loads from outside, shown before you apply it.
- **Your own CSS stays.** The theme goes between two marker lines at the top of Custom CSS; whatever
  else is there stays, after it, so your own rules still win. `none` takes away only the theme.

## Limits

- Jellyfin 12 does not load Custom CSS on its own dashboard (the settings pages), so those keep
  Jellyfin's look; everything the family sees (sign-in, home, libraries, title pages, the player) wears
  the theme.
- The Jellyfin apps for TVs and phones draw their own screens; themes apply to the web pages (and to
  apps that show them, such as Jellyfin Media Player).
- After a change, reload Jellyfin in the browser.

## Adding a theme to the catalog

Add an entry to `plugins/jellyfin-themes/catalog.json` with `id`, `name`, `author`, `homepage`,
`license`, `version`, `source` (a file at a tag, not a branch), `sha256`, and `outside` (what it still
loads from outside, in words). `sf-plugins theme jellyfin URL --check` gives the SHA-256 and the hosts.
Prefer a single, self-contained file (many themes publish a "minified build").
