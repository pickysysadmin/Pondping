"""goosepix — the VGA pixel-art goose toolkit behind the Pondping icon.

Pillow only, no numpy, fully deterministic: the same code always produces
byte-identical PNGs, so the art is regenerated, never hand-edited.

How the look is made:
  1. The goose is a vector profile in a 256x256 design space (paths in `G`).
  2. Each path is flattened to a polygon and rasterised WITHOUT anti-aliasing
     straight onto a tiny canvas (64x64 for the app icon), which is what makes
     the pixels look hand-placed rather than downscaled.
  3. Shading is done with rim masks (the shape minus itself shifted by one
     pixel gives a one-pixel highlight / shadow edge), and a one-pixel dark
     outline is the dilated silhouette minus the silhouette.
  4. Backgrounds are hard-banded vertical gradients (the 256-colour VGA look).
  5. The canvas is scaled up nearest-neighbour to the output size.
"""
import re
from PIL import Image, ImageChops, ImageDraw, ImageFilter

# ---------------------------------------------------------------- goose geometry (256 space, facing right)
G = {
    "body": "M 40 176 L 20 158 L 50 164 C 70 150 120 146 160 156 C 186 164 198 186 190 206 "
            "C 180 226 140 236 100 232 C 68 228 46 212 40 176 Z",
    "breast": "M 150 156 C 180 164 198 186 190 206 C 180 224 154 232 126 230 C 140 208 146 182 150 156 Z",
    "wing": "M 52 170 C 86 156 130 160 150 176 C 140 198 108 208 70 202 C 56 196 48 182 52 170 Z",
    "neck": "M 126 182 C 132 150 134 120 128 96 C 124 80 126 60 140 50 C 156 38 182 42 190 58 "
            "C 193 64 194 70 194 76 L 192 102 C 178 110 168 124 166 144 C 164 160 164 172 168 184 Z",
    "beak": "M 188 70 C 210 70 228 76 242 88 C 230 97 210 101 190 103 Z",
    "chin": "M 150 72 C 164 80 180 90 194 102 C 184 118 164 122 150 112 C 142 102 142 82 150 72 Z",
}
EYE = (172, 64)        # eye centre in design space
NOSTRIL = (214, 82)


def hexc(h):
    h = h.lstrip("#")
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


OUTLINE = hexc("120c1c")


def palette(**over):
    """The house goose palette; pass hex overrides, e.g. palette(head_hi="4e5a7a")."""
    p = dict(body="8a5a34", body_hi="b98450", body_lo="4e301a", wing="6a4226", wing_lo="3e2614",
             breast="dcc8a8", breast_lo="a8906c", head="1d1b2a", head_hi="5a4f78", beak="34323f",
             beak_hi="6e6a80", chin="f6f0e6", chin_lo="c4b4c8", eye="ffffff", pupil="0c0a12")
    p.update(over)
    return {k: hexc(v) for k, v in p.items()}


def box(canvas, scale, ox, oy):
    """Map design space onto a canvas: (ox, oy, sx, sy)."""
    s = canvas / 256 * scale
    return (ox, oy, s, s)


# ---------------------------------------------------------------- path flattening
def flatten(d, sx, sy, ox, oy, steps=14):
    """Absolute-coordinate M/L/C/Z path -> list of canvas points."""
    toks = re.findall(r"[MCLZ]|-?\d+(?:\.\d+)?", d)
    pts, i, cur, cmd = [], 0, (0, 0), None
    while i < len(toks):
        t = toks[i]
        if t in "MCLZ":
            cmd = t
            i += 1
            if t == "Z":
                continue
        if cmd in ("M", "L"):
            cur = (float(toks[i]), float(toks[i + 1]))
            i += 2
            pts.append(cur)
        elif cmd == "C":
            c = [float(x) for x in toks[i:i + 6]]
            i += 6
            p0, p1, p2, p3 = cur, (c[0], c[1]), (c[2], c[3]), (c[4], c[5])
            for k in range(1, steps + 1):
                u = k / steps
                v = 1 - u
                pts.append((v**3 * p0[0] + 3 * v * v * u * p1[0] + 3 * v * u * u * p2[0] + u**3 * p3[0],
                            v**3 * p0[1] + 3 * v * v * u * p1[1] + 3 * v * u * u * p2[1] + u**3 * p3[1]))
            cur = p3
    return [(ox + x * sx, oy + y * sy) for x, y in pts]


# ---------------------------------------------------------------- masks ('L' images, 0 or 255)
def blank(W, H):
    return Image.new("L", (W, H), 0)


def poly(W, H, pts):
    m = blank(W, H)
    ImageDraw.Draw(m).polygon(pts, fill=255)
    return m


def AND(a, b): return ImageChops.multiply(a, b)
def OR(a, b): return ImageChops.lighter(a, b)
def SUB(a, b): return ImageChops.subtract(a, b)


def shift(m, dx, dy):
    o = blank(*m.size)
    o.paste(m, (dx, dy))
    return o


def dilate(m, n=1):
    for _ in range(n):
        m = m.filter(ImageFilter.MaxFilter(3))
    return m


def paint(cv, m, col):
    cv.paste(col, (0, 0), m)


def gradient(cv, y0, y1, stops):
    """Hard-banded vertical gradient through the colour `stops` (VGA sky/water)."""
    W = cv.size[0]
    px = cv.load()
    n = len(stops) - 1
    for y in range(y0, y1):
        t = (y - y0) / max(1, (y1 - y0 - 1)) * n
        k = min(int(t), n - 1)
        col = stops[k + 1] if t - k >= .5 else stops[k]
        for x in range(W):
            px[x, y] = col


def upscale(cv, size):
    return cv.resize((size, size), Image.NEAREST).convert("RGBA")


# ---------------------------------------------------------------- drawing
def shape(cv, bx, d, col, outline=True):
    """Fill one design-space path, optionally with the 1px dark outline."""
    ox, oy, sx, sy = bx
    W, H = cv.size
    m = poly(W, H, flatten(d, sx, sy, ox, oy))
    if outline:
        paint(cv, SUB(dilate(m), m), OUTLINE)
    paint(cv, m, col)
    return m


def goose(cv, pal, bx, rim=1, eye_min=2):
    """Paint the goose. `eye_min` keeps a readable round eye when the goose is drawn small."""
    W, H = cv.size
    ox, oy, sx, sy = bx
    m = {k: poly(W, H, flatten(d, sx, sy, ox, oy)) for k, d in G.items()}
    m["breast"] = AND(m["breast"], m["body"])
    m["wing"] = AND(m["wing"], m["body"])
    m["chin"] = AND(m["chin"], m["neck"])
    whole = OR(OR(m["body"], m["neck"]), m["beak"])
    paint(cv, SUB(dilate(whole), whole), OUTLINE)

    def shaded(mask, base, hi=None, lo=None):
        paint(cv, mask, base)
        if lo:
            paint(cv, SUB(mask, shift(mask, -rim, -rim)), lo)
        if hi:
            paint(cv, SUB(mask, shift(mask, rim, rim)), hi)

    shaded(m["body"], pal["body"], pal.get("body_hi"), pal.get("body_lo"))
    shaded(m["breast"], pal["breast"], pal.get("breast_hi"), pal.get("breast_lo"))
    shaded(m["wing"], pal["wing"], None, pal.get("wing_lo"))
    shaded(m["neck"], pal["head"], pal.get("head_hi"), pal.get("head_lo"))
    shaded(m["beak"], pal["beak"], pal.get("beak_hi"), None)
    shaded(m["chin"], pal["chin"], None, pal.get("chin_lo"))

    d = ImageDraw.Draw(cv)
    ex, ey = ox + EYE[0] * sx, oy + EYE[1] * sy
    r = max(eye_min, round(6 * min(sx, sy)))
    if r <= 1:
        d.rectangle([int(ex) - 1, int(ey) - 1, int(ex), int(ey)], fill=pal["eye"])
        d.point((int(ex), int(ey)), fill=pal["pupil"])
    else:
        d.ellipse([ex - r, ey - r, ex + r, ey + r], fill=pal["eye"])
        pr = max(1, r * 0.6)
        d.ellipse([ex - pr + r * .3, ey - pr, ex + pr + r * .3, ey + pr], fill=pal["pupil"])
        if r >= 3:
            d.point((int(ex - r * .2), int(ey - r * .4)), fill=pal["eye"])
    d.point((int(ox + NOSTRIL[0] * sx), int(oy + NOSTRIL[1] * sy)), fill=pal["pupil"])


def sprite(d, rows, x0, y0, cols, outline=OUTLINE):
    """Hand-placed pixel sprite (list of strings, '.' = clear) with a 1px outline ring."""
    filled = {(x, y) for y, r in enumerate(rows) for x, c in enumerate(r) if c != "."}
    ring = {(x + dx, y + dy) for x, y in filled for dx in (-1, 0, 1) for dy in (-1, 0, 1)} - filled
    for x, y in ring:
        d.point((x0 + x, y0 + y), fill=outline)
    for y, r in enumerate(rows):
        for x, c in enumerate(r):
            if c != ".":
                d.point((x0 + x, y0 + y), fill=cols[c])


# ---------------------------------------------------------------- wardrobe
def toque(cv, bx, red="d8323a", fold="a01e26", band="f4f0ea"):
    shape(cv, bx, "M 132 48 C 130 8 194 6 196 46 Z", hexc(red))
    shape(cv, bx, "M 156 16 L 158 44 M 174 14 L 176 44", hexc(fold), outline=False)
    shape(cv, bx, "M 126 40 L 200 38 L 202 52 L 126 54 Z", hexc(band))
    ox, oy, sx, sy = bx
    d = ImageDraw.Draw(cv)
    cx, cy, r = ox + 162 * sx, oy + 6 * sy, 9 * sx
    d.ellipse([cx - r - 1, cy - r - 1, cx + r + 1, cy + r + 1], fill=OUTLINE)
    d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=hexc(band))


def scarf(cv, bx, base, stripe, accent=None):
    """Knit scarf round the lower neck with one tail hanging; `accent` adds plaid cross-stripes."""
    base, stripe = hexc(base), hexc(stripe)
    shape(cv, bx, "M 120 158 L 140 160 L 132 200 L 112 196 Z", base)                        # tail
    shape(cv, bx, "M 112 192 L 134 196 L 132 204 L 110 200 Z", stripe, outline=False)       # tail band
    shape(cv, bx, "M 120 132 C 140 138 160 136 176 128 L 178 150 C 160 158 140 160 120 154 Z", base)  # wrap
    shape(cv, bx, "M 121 140 C 140 146 160 144 177 136 L 177 140 C 160 148 140 150 121 144 Z", stripe,
          outline=False)
    if accent:
        accent = hexc(accent)
        shape(cv, bx, "M 136 136 L 142 137 L 142 158 L 136 157 Z", accent, outline=False)
        shape(cv, bx, "M 156 134 L 162 133 L 162 154 L 156 155 Z", accent, outline=False)
        shape(cv, bx, "M 118 176 L 134 179 L 133 183 L 117 180 Z", accent, outline=False)
