#!/usr/bin/env python3
"""svg2ascii.py - trace the outline of a vector drawing into ASCII art.

    python3 anvil/art/svg2ascii.py anvil/art/anvil.svg --cols 40

How it works:
  1. The SVG is rendered (cairosvg) so that one character cell is CW x CH pixels.
  2. The outline is extracted: every edge of the filled shape (outside edges and holes), plus
     detail lines stroked in red (#f00), which are drawn as single lines.
  3. Every candidate character (_ / \\ | ( ) - ' . , ` and a few more) is drawn in a monospace font
     into a cell of the same size. Both the outline and the glyphs are blurred a little, so a line
     that is a pixel or two off still matches.
  4. Each cell gets the glyph whose ink looks most like the outline inside it (cosine similarity),
     or a space when the cell holds almost no outline. A glyph is chosen for its actual shape,
     so a slanted edge becomes / or \\, a floor becomes _, a curve becomes ( or ).

Needs: cairosvg, numpy, Pillow, and the DejaVu Sans Mono font (a build-time tool only; the logo it
prints is pasted into anvil/anvil).
"""
import argparse
import io
import sys

import cairosvg
import numpy as np
from PIL import Image, ImageDraw, ImageFont

GLYPHS = " _-|/\\()'.,`"   # the classic line-art set
# Small marks (. , ' `) fit almost any short edge; a little preference for the strong strokes keeps
# long edges as solid lines (________ rather than ,,,,,,,,) and leaves the marks for curve turns.
WEIGHT = {"_": 1.10, "|": 1.04, "/": 1.04, "\\": 1.04, "-": 0.97, "(": 0.97, ")": 0.97,
          ".": 0.90, ",": 0.90, "'": 0.90, "`": 0.90}
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"


def blur(a, r):
    """box blur, radius r, applied twice (close to a gaussian)"""
    if r <= 0:
        return a
    k = 2 * r + 1
    for _ in range(2):
        p = np.pad(a, ((r, r), (0, 0)), mode="edge")
        c = p.cumsum(0)
        c = np.vstack([np.zeros((1, c.shape[1])), c])
        a = (c[k:] - c[:-k]) / k
        p = np.pad(a, ((0, 0), (r, r)), mode="edge")
        c = p.cumsum(1)
        c = np.hstack([np.zeros((c.shape[0], 1)), c])
        a = (c[:, k:] - c[:, :-k]) / k
    return a


def outline(mask, thick):
    """a band `thick` pixels wide each side of the shape's border (centred on the true edge)"""
    grow, shrink = mask.copy(), mask.copy()
    for dy in range(-thick, thick + 1):
        for dx in range(-thick, thick + 1):
            if dx * dx + dy * dy > thick * thick:
                continue
            m = np.roll(np.roll(mask, dy, 0), dx, 1)
            grow |= m
            shrink &= m
    return grow & ~shrink


def glyph_bitmaps(cw, ch):
    """each glyph drawn the way a terminal draws it: same cell, same baseline"""
    size = ch / 1.18
    font = ImageFont.truetype(FONT, int(round(size)))
    # scale so the font's advance width fills exactly one cell
    adv = font.getlength("M")
    font = ImageFont.truetype(FONT, max(1, int(round(size * cw / adv))))
    asc, desc = font.getmetrics()
    top = (ch - (asc + desc)) / 2
    maps = {}
    for g in GLYPHS:
        im = Image.new("L", (cw, ch), 0)
        ImageDraw.Draw(im).text((0, top), g, font=font, fill=255)
        maps[g] = np.asarray(im, dtype=float) / 255
    return maps


def render(svg, cols, cw, ch, thick, blur_r):
    png = cairosvg.svg2png(url=svg, output_width=cols * cw)
    im = Image.open(io.BytesIO(png)).convert("RGBA")
    a = np.asarray(im, dtype=float)
    opaque = a[..., 3] > 127
    # red strokes are detail lines: drawn as one line each, not cut out of the shape
    red = opaque & (a[..., 0] > 160) & (a[..., 1] < 100) & (a[..., 2] < 100)
    # the shape: everything opaque and dark, red lines included; white cuts through it (holes)
    mask = opaque & ((a[..., :3].mean(2) < 128) | red)
    mask, red = np.pad(mask, ch * 2), np.pad(red, ch * 2)        # room all round, and for shifting
    return blur((outline(mask, thick) | red).astype(float), blur_r)


def cells(edge, dy, dx, cw, ch, tmpl, norms, min_ink):
    """the grid laid over the outline at offset (dy, dx): characters and total match quality"""
    e = edge[dy:, dx:]
    rows, cols = e.shape[0] // ch, e.shape[1] // cw
    lines, total = [], 0.0
    for r in range(rows):
        line = ""
        for c in range(cols):
            cell = e[r * ch:(r + 1) * ch, c * cw:(c + 1) * cw]
            ink = cell.sum() / (cw * ch)
            if ink < min_ink:
                line += " "
                continue
            n = np.sqrt((cell * cell).sum())
            best, score = " ", 0.0
            for g, t in tmpl.items():
                s = (cell * t).sum() / (n * norms[g] + 1e-9) * WEIGHT.get(g, 1.0)
                if s > score:
                    best, score = g, s
            line += best
            total += score * ink        # well-matched cells that carry a lot of outline count most
        lines.append(line.rstrip())
    return lines, total


def trace(svg, cols, cw, ch, thick, blur_r, min_ink):
    edge = render(svg, cols, cw, ch, thick, blur_r)
    tmpl = {g: blur(b, blur_r) for g, b in glyph_bitmaps(cw, ch).items() if g != " "}
    norms = {g: np.sqrt((t * t).sum()) for g, t in tmpl.items()}
    # where the grid falls on the drawing changes everything (an edge on a cell's floor is a clean _,
    # one through its middle is a -): try sub-cell offsets and keep the best fit
    best = None
    for dy in range(0, ch, 2):
        for dx in range(0, cw, 3):
            lines, total = cells(edge, dy, dx, cw, ch, tmpl, norms, min_ink)
            if best is None or total > best[1]:
                best = (lines, total)
    lines = best[0]
    while lines and not lines[0].strip():
        lines.pop(0)
    while lines and not lines[-1].strip():
        lines.pop()
    indent = min(len(l) - len(l.lstrip()) for l in lines if l.strip())
    return [l[indent:] for l in lines]


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("svg")
    ap.add_argument("--cols", type=int, default=40, help="width of the drawing in characters")
    ap.add_argument("--cell", default="12x24", help="pixels per character cell, WxH (terminal cells are about 1:2)")
    ap.add_argument("--thick", type=int, default=2, help="outline thickness in pixels")
    ap.add_argument("--blur", type=int, default=2, help="matching tolerance in pixels")
    ap.add_argument("--min-ink", type=float, default=0.035, help="less outline than this in a cell = a space")
    ap.add_argument("--bash", action="store_true", help="print as a bash array of single-quoted lines")
    o = ap.parse_args()
    cw, ch = (int(v) for v in o.cell.split("x"))
    art = trace(o.svg, o.cols, cw, ch, o.thick, o.blur, o.min_ink)
    if o.bash:
        for l in art:
            print("    '" + l.replace("'", "'\\''") + "'")
    else:
        print("\n".join(art))


if __name__ == "__main__":
    sys.exit(main())
