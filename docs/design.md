# One look: the design tokens

The dashboard, the Android app and Jellyfin's Forge theme take their look from one file,
`design/tokens.json`:

| Token group | What |
|---|---|
| `color.dark`, `color.light` | surfaces (`bg`, `surface-lowest` ... `surface-highest`), lines, text (`text`, `muted`, `faint`), the accent and its soft form, status colours (`ok`, `warn`, `bad`, `info`) with soft backgrounds |
| `ember` | the ember gradient (three stops) and `ember-ink`, the text on it |
| `chart` | the chart colours: CPU, memory, disk, network in/out, disk read/write |
| `radius` | corners: `sm` 10, `control` 14, `field` 16, `card` 20, `dialog` 24 |
| `font.heading` | Space Grotesk (SIL OFL; shipped with the dashboard, inlined in the Jellyfin theme, bundled in the app) |
| `app` | a colour per web app (Jellyfin violet, Sonarr cyan ...): the app's tiles, the dashboard's app initials |

## Changing it

Edit `design/tokens.json`, then:

```bash
tools/tokens.py                                                     # the dashboard and Jellyfin's Forge theme
tools/tokens.py --dart ../serverforge-app/lib/src/tokens.dart       # the app
tools/tokens.py --check                                             # change nothing; exit 1 if out of date
```

`tools/tokens.py` writes:

- the token block in `dashboard/static/style.css` (CSS variables, light by default, dark when the
  system asks);
- the token block in `plugins/jellyfin-themes/forge.css` (`--sf-*`, the dark theme);
- the app's `lib/src/tokens.dart` (`Tokens.dark`, `Tokens.light`, flat `TokensDark.*` /
  `TokensLight.*` constants for `const` use, `Tokens.ember1..3`, the chart colours, radii, app colours).

It also checks contrast, in both themes: body and muted text on their backgrounds, the accent's ink on
the accent and the accent on the page, and each status colour on its soft background must reach 4.5:1
(WCAG AA); a token change that breaks that is refused.

`tests/test_design.sh` checks that the stylesheets are up to date with the tokens, that the dashboard's
stylesheet uses no colours of its own (only tokens) and every token it uses exists, that the Dart output
is complete, and that Jellyfin's Forge theme loads nothing from outside.

## The shared language

- **Surfaces:** warm charcoal in the dark theme, warm cream in the light one; cards are filled, without
  borders, 20 px corners.
- **The accent:** ember. The one big action of a screen is the ember gradient with a soft glow (the
  app's sign-in button, the dashboard's sign-in, Jellyfin's Play).
- **Headings:** Space Grotesk. Body text: the system's own font.
- **Status at a glance:** the overview opens with a status card ("Healthy / All good", red when
  something is wrong) and ring gauges (CPU, memory, disk) that turn amber from 75% and red from 90%.
- **Navigation:** pills; the selected item in the accent's soft colour.
