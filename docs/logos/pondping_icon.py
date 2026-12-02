#!/usr/bin/env python3
"""Pondping app icon: a VGA pixel-art Canada goose honking a "!" on a summer pond.

    python3 pondping_icon.py                      # writes out/AppIcon-1024.png + out/sheet.png (all variants)
    python3 pondping_icon.py --variant bell       # render another variant as out/AppIcon-1024.png
    python3 pondping_icon.py --appiconset PATH    # also write the light + dark PNGs and Contents.json (Xcode)
    python3 pondping_icon.py --check PATH         # exit 1 if a PNG or appiconset's pixels differ from the code

Everything is drawn in code on a 64x64 canvas and scaled x16 nearest-neighbour to
1024x1024: opaque, square, no alpha (iOS applies the rounded mask itself).
Deterministic: the same code always gives the same pixels. Don't hand-edit the PNG;
change the code and regenerate. See README.md.
"""
import argparse
import json
import pathlib
import random
import sys

from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

import goosepix as gp
from goosepix import hexc

C = 64                                    # canvas pixels
SIZE = 1024                               # App Store icon size
HERE = pathlib.Path(__file__).resolve().parent
DAY = gp.palette(head_hi="4e5a7a")        # daylight goose palette


# ---------------------------------------------------------------- helpers
def grad(cv, y0, y1, *cols):
    """Hard-banded vertical gradient (the VGA sky/water look) through hex colour stops."""
    gp.gradient(cv, y0, y1, [hexc(c) for c in cols])


def ring(d, cx, cy, rx, ry, col, gaps=()):
    """A broken pixel ripple ellipse; `gaps` are (start, end) degree spans left out."""
    spans, a = [], 0
    for g0, g1 in sorted(gaps):
        spans.append((a, g0))
        a = g1
    spans.append((a, 360))
    for a0, a1 in spans:
        if a1 > a0:
            d.arc([cx - rx, cy - ry, cx + rx, cy + ry], a0, a1, fill=hexc(col))


def blob(cv, draw, col, hi=None, lo=None, outline=True):
    """Fill a shape drawn onto a mask by `draw(ImageDraw)`, with the house dark outline and 1px rim shading
    (highlight top-left, shadow bottom-right)."""
    m = gp.blank(*cv.size)
    draw(ImageDraw.Draw(m))
    if outline:
        gp.paint(cv, gp.SUB(gp.dilate(m), m), gp.OUTLINE)
    gp.paint(cv, m, hexc(col))
    if lo:
        gp.paint(cv, gp.SUB(m, gp.shift(m, -1, -1)), hexc(lo))
    if hi:
        gp.paint(cv, gp.SUB(m, gp.shift(m, 1, 1)), hexc(hi))
    return m


def speech(cv, x0, y0, x1, y1, tail):
    """White pixel speech bubble; `tail` is a triangle (3 points) aimed at the beak."""
    def shape(m):
        m.rounded_rectangle([x0, y0, x1, y1], radius=5, fill=255)
        m.polygon(tail, fill=255)
    blob(cv, shape, "ffffff", None, "c8d8ec")


# Hand-placed sprites: list of strings, '.' = clear, letters = colour keys. gp.sprite adds the outline.
BANG = ["RRR", "RRR", "RRR", "RRR", "RRR", "...", "RRR", "RRR"]
BANG_COLS = {"R": hexc("e8343c")}
RING_BELL = [".....kk.....", "....YYYY....", "...YyYYYY...", "..YyYYYYYY..", "..YyYYYYYY..",
             "..YyYYYYYY..", ".YYyYYYYYYY.", ".YYYYYYYYYY.", "YYYYYYYYYYYY", "oooooooooooo", ".....kk....."]
BELL_COLS = {"Y": hexc("ffd84a"), "y": hexc("fff4b0"), "o": hexc("c8901e"), "k": hexc("8a5a14")}


def ringing_bell(cv, x, y, wiggle="e8a030"):
    """12x11 gold bell at (x, y) with shake lines either side."""
    d = ImageDraw.Draw(cv)
    gp.sprite(d, RING_BELL, x, y, BELL_COLS)
    c = hexc(wiggle)
    for sx, dx in ((x - 3, -1), (x + 14, 1)):
        d.line([sx, y + 3, sx + dx, y + 5], fill=c)
        d.line([sx, y + 7, sx + dx, y + 9], fill=c)


# ---------------------------------------------------------------- big goose head (close-up crop)
# Neck + beak + chin only, rim-lit so the black head separates from dark
# backgrounds, with a lower chin patch and a higher eye so the eye survives small sizes.
RIM = hexc("6a78b0")
EG = dict(gp.G, chin="M 146 84 C 160 90 178 98 194 104 C 184 118 164 122 150 116 C 140 108 140 94 146 84 Z")
HEAD_EYE = (178, 58)


def big_head(cv, S, ox, oy, eye="open"):
    """Draw the close-up head. S = scale (~.32-.38 fills the icon), (ox, oy) = canvas position of the
    back-top of the neck. Beak tip lands at (ox + 124*S, oy + 48*S)."""
    bx = (ox - 118 * S, oy - 40 * S, S, S)
    W, H = cv.size
    x0, y0, sx, sy = bx
    m = {k: gp.poly(W, H, gp.flatten(EG[k], sx, sy, x0, y0)) for k in ("neck", "beak", "chin")}
    m["chin"] = gp.AND(m["chin"], m["neck"])
    whole = gp.OR(m["neck"], m["beak"])
    gp.paint(cv, gp.SUB(gp.dilate(whole), whole), gp.OUTLINE)

    def shaded(mask, base, hi=None, lo=None):
        gp.paint(cv, mask, base)
        if lo:
            gp.paint(cv, gp.SUB(mask, gp.shift(mask, -1, -1)), lo)
        if hi:
            gp.paint(cv, gp.SUB(mask, gp.shift(mask, 1, 1)), hi)

    shaded(m["neck"], DAY["head"], DAY["head_hi"])
    gp.paint(cv, gp.SUB(m["neck"], m["neck"].filter(ImageFilter.MinFilter(3))), RIM)
    shaded(m["beak"], DAY["beak"], DAY["beak_hi"])
    shaded(m["chin"], DAY["chin"], None, DAY["chin_lo"])
    eyes(ImageDraw.Draw(cv), round(x0 + HEAD_EYE[0] * sx), round(y0 + HEAD_EYE[1] * sy), eye)


def eyes(d, x, y, kind):
    """Eye moods: open, wide, happy (^), closed (-), up, angry, x."""
    w, k = DAY["eye"], DAY["pupil"]
    if kind == "happy":
        for p in ((x - 2, y + 1), (x - 1, y), (x, y - 1), (x + 1, y), (x + 2, y + 1)):
            d.point(p, fill=w)
    elif kind == "closed":
        d.line([x - 2, y + 1, x + 2, y + 1], fill=w)
    elif kind == "x":
        for i in range(-2, 3):
            d.point((x + i, y + i), fill=w)
            d.point((x + i, y - i), fill=w)
    elif kind == "up":
        d.ellipse([x - 2, y - 2, x + 2, y + 2], fill=w)
        d.rectangle([x, y - 2, x + 1, y - 1], fill=k)
    elif kind == "wide":
        d.ellipse([x - 3, y - 3, x + 3, y + 3], fill=w)
        d.rectangle([x, y - 1, x + 1, y], fill=k)
    elif kind == "angry":
        d.ellipse([x - 2, y - 2, x + 2, y + 2], fill=w)
        d.rectangle([x, y - 1, x + 1, y], fill=k)
        d.line([x - 3, y - 4, x + 3, y - 2], fill=w)
    else:
        d.ellipse([x - 2, y - 2, x + 2, y + 2], fill=w)
        d.rectangle([x, y - 1, x + 1, y], fill=k)


# ---------------------------------------------------------------- scenes
def pond(cx=24):
    """Summer pond: banded sky, cloud, two-tone far shore, banded water, ripple rings round a
    full floating goose centred at x=cx. The goose's beak tip is at about (cx + 25, 28)."""
    cv = Image.new("RGB", (C, C))
    grad(cv, 0, 30, "2a6ad0", "3e86e0", "62a6ee", "92c6f6")
    d = ImageDraw.Draw(cv)
    d.ellipse([4, 6, 18, 10], fill=hexc("ffffff"))
    d.line([6, 10, 16, 10], fill=hexc("c8dcf0"))
    d.polygon([(0, 26), (16, 21), (34, 25), (50, 20), (64, 24), (64, 31), (0, 31)], fill=hexc("3e9a3e"))
    d.polygon([(0, 29), (24, 26), (48, 29), (64, 27), (64, 31), (0, 31)], fill=hexc("2e7a32"))
    grad(cv, 30, 64, "3a7ac8", "2a62aa", "1e4a88", "163a70")
    cy = 51
    for rx, ry, col in ((18, 6, "8cc4f4"), (25, 9, "5a9ee0"), (31, 12, "3e7cc4")):
        ring(d, cx, cy, rx, ry, col, gaps=((200, 340),))
    gp.goose(cv, DAY, (cx - 108 * .19, cy - 206 * .19, .19, .19))
    return cv


def night_pond(cx=24):
    """The same layout at night: stars, a crescent moon, dark water, gold ripples."""
    cv = Image.new("RGB", (C, C))
    grad(cv, 0, 32, "0e0c2a", "1a1844", "2a2460", "463478", "6a4a8c")
    d = ImageDraw.Draw(cv)
    rnd = random.Random(7)                                    # fixed seed keeps it deterministic
    for _ in range(14):
        d.point((rnd.randint(0, 36), rnd.randint(0, 22)), fill=hexc(rnd.choice(("ffffff", "c8c0f0", "fff0a0"))))
    d.ellipse([6, 4, 14, 12], fill=hexc("fff0c0"))
    d.ellipse([8, 3, 16, 11], fill=hexc("1a1844"))
    grad(cv, 32, 64, "1e1a4a", "16143a", "0e0c2a")
    d.line([0, 32, 63, 32], fill=hexc("3a2e6a"))
    cy = 51
    for rx, ry, col in ((18, 6, "ffe14d"), (25, 9, "f0a030"), (31, 12, "a8602a")):
        ring(d, cx, cy, rx, ry, col, gaps=((200, 340),))
    gp.goose(cv, gp.palette(head_hi="5a4f78", body="7a4e2e", breast="c8b494"), (cx - 108 * .19, cy - 206 * .19, .19, .19))
    return cv


# ---------------------------------------------------------------- variants
def pondping():
    """THE APP ICON. Goose on the summer pond honking a '!' speech bubble."""
    cv = pond(cx=24)
    speech(cv, 39, 4, 57, 19, [(42, 16), (48, 18), (46, 24)])
    gp.sprite(ImageDraw.Draw(cv), BANG, 47, 8, BANG_COLS, outline=hexc("ffffff"))
    return cv


def bell():
    """Example variation: same scene, a ringing bell in a bigger bubble instead of the '!'."""
    cv = pond(cx=22)
    speech(cv, 35, 3, 59, 21, [(40, 17), (47, 19), (44, 25)])
    ringing_bell(cv, 41, 7)
    return cv


def night():
    """The iOS dark-mode icon: the night scene with the same '!' bubble."""
    cv = night_pond(cx=24)
    speech(cv, 39, 4, 57, 19, [(42, 16), (48, 18), (46, 24)])
    gp.sprite(ImageDraw.Draw(cv), BANG, 47, 8, BANG_COLS, outline=hexc("ffffff"))
    return cv


def head():
    """Example variation: close-up big head honking the bubble (for small-size contexts)."""
    cv = Image.new("RGB", (C, C))
    grad(cv, 0, 64, "62a6ee", "4e94e0", "3a7ac8", "2a62aa", "1e4a88")
    d = ImageDraw.Draw(cv)
    for rx, ry, col in ((22, 4, "8cc4f4"), (30, 6, "5a9ee0")):
        ring(d, 24, 58, rx, ry, col, gaps=((190, 350),))
    big_head(cv, .36, -4, 18, eye="wide")
    speech(cv, 36, 4, 56, 22, [(40, 19), (46, 21), (38, 28)])
    gp.sprite(d, BANG, 45, 8, BANG_COLS, outline=hexc("ffffff"))
    return cv


VARIANTS = {"pondping": pondping, "bell": bell, "night": night, "head": head}
DEFAULT = "pondping"
DARK_DEFAULT = "night"                    # iOS dark-appearance icon
LIGHT_FILE, DARK_FILE = "AppIcon-1024.png", "AppIcon-Dark-1024.png"


# ---------------------------------------------------------------- output
def render(name):
    return VARIANTS[name]().resize((SIZE, SIZE), Image.NEAREST)


def squircle(img, px):
    """Preview only: approximate the iOS rounded mask at `px` pixels."""
    big = Image.new("L", (px * 4, px * 4), 0)
    ImageDraw.Draw(big).rounded_rectangle([0, 0, px * 4 - 1, px * 4 - 1], radius=int(px * 4 * .2237), fill=255)
    out = img.resize((px, px), Image.LANCZOS if px < 128 else Image.NEAREST).convert("RGBA")
    out.putalpha(big.resize((px, px), Image.LANCZOS))
    return out


def sheet(icons, path):
    """Every variant masked at 256/120/60/40 px on iOS dark and light backgrounds."""
    sizes = (256, 120, 60, 40)
    cell = sum(sizes) + 30 * len(sizes) + 30
    rowh = 256 + 40
    W, H = cell * 2, rowh * len(icons) + 20
    sh = Image.new("RGBA", (W, H))
    d = ImageDraw.Draw(sh)
    d.rectangle([0, 0, cell, H], fill=hexc("1c1c1e"))
    d.rectangle([cell, 0, W, H], fill=hexc("f2f2f7"))
    try:
        font = ImageFont.truetype("DejaVuSans.ttf", 14)
    except OSError:
        font = ImageFont.load_default()
    for i, (name, img) in enumerate(icons.items()):
        y = 10 + i * rowh
        for side, txt in ((0, "ffffff"), (cell, "1c1c1e")):
            x = side + 20
            for s in sizes:
                sh.alpha_composite(squircle(img, s), (x, y + (256 - s) // 2))
                x += s + 30
            d.text((side + 20, y + 262), name, fill=hexc(txt), font=font)
    sh.save(path)


def write_appiconset(img, dark, folder):
    """Write the light and dark 1024 PNGs and point the existing Contents.json slots at them.

    Pondping is multiplatform, so the set has iOS light and dark slots plus the Mac sizes.
    Rewriting Contents.json from scratch (iOS-only) would silently drop the Mac icon (#30).
    Instead this fills the iOS light slot and the Mac 512@2x slot with the day icon and the
    iOS dark slot with the night one, leaving any other entries alone. The Mac has no dark
    app icon slot, so it always shows the day icon; actool derives its smaller sizes.
    """
    folder.mkdir(parents=True, exist_ok=True)
    img.save(folder / LIGHT_FILE)
    dark.save(folder / DARK_FILE)
    path = folder / "Contents.json"
    contents = json.loads(path.read_text()) if path.exists() else {
        "images": [{"idiom": "universal", "platform": "ios", "size": "1024x1024"},
                   {"appearances": [{"appearance": "luminosity", "value": "dark"}],
                    "idiom": "universal", "platform": "ios", "size": "1024x1024"},
                   {"idiom": "mac", "scale": "2x", "size": "512x512"}],
        "info": {"author": "xcode", "version": 1}}
    for slot in contents["images"]:
        is_dark = any(a.get("value") == "dark" for a in slot.get("appearances", []))
        if slot.get("platform") == "ios":
            slot["filename"] = DARK_FILE if is_dark else LIGHT_FILE
        elif slot.get("idiom") == "mac" and slot.get("size") == "512x512" and slot.get("scale") == "2x":
            slot["filename"] = LIGHT_FILE
    path.write_text(json.dumps(contents, indent=2) + "\n")


def same_pixels(png, img):
    old = Image.open(png).convert("RGB")
    return old.size == img.size and ImageChops.difference(old, img.convert("RGB")).getbbox() is None


def check(target, variant, dark_variant):
    """A PNG is compared with --variant; an .appiconset folder has both its PNGs compared."""
    pairs = ([(target / LIGHT_FILE, variant), (target / DARK_FILE, dark_variant)] if target.is_dir()
             else [(target, variant)])
    ok = True
    for png, name in pairs:
        if same_pixels(png, render(name)):
            print(f"OK: {png} ({name})")
        else:
            print(f"DIFFERS: {png} is not what the code draws for '{name}'")
            ok = False
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--variant", default=DEFAULT, choices=sorted(VARIANTS))
    ap.add_argument("--dark-variant", default=DARK_DEFAULT, choices=sorted(VARIANTS),
                    help="the iOS dark-appearance icon")
    ap.add_argument("--out", type=pathlib.Path, default=HERE / "out")
    ap.add_argument("--appiconset", type=pathlib.Path, help="e.g. Pondping/Assets.xcassets/AppIcon.appiconset")
    ap.add_argument("--check", type=pathlib.Path,
                    help="compare a PNG (against --variant) or an .appiconset folder (both icons) with the code")
    a = ap.parse_args()

    if a.check:
        sys.exit(0 if check(a.check, a.variant, a.dark_variant) else 1)

    img, dark = render(a.variant), render(a.dark_variant)
    a.out.mkdir(parents=True, exist_ok=True)
    img.save(a.out / LIGHT_FILE)
    dark.save(a.out / DARK_FILE)
    sheet({n: render(n) for n in VARIANTS}, a.out / "sheet.png")
    print(f"wrote {a.out / LIGHT_FILE} ({a.variant}), {a.out / DARK_FILE} ({a.dark_variant}) + {a.out / 'sheet.png'}")
    if a.appiconset:
        write_appiconset(img, dark, a.appiconset)
        print(f"wrote {a.appiconset}/{LIGHT_FILE}, {DARK_FILE} + Contents.json")


if __name__ == "__main__":
    main()
