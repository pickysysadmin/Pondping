# Pondping app icon

The Pondping icon is a **VGA-era pixel-art Canada goose** floating on a summer pond and
honking a speech bubble with a red "!". It's drawn entirely in code, so it can always be
regenerated exactly. **Don't edit the PNG by hand. Change the code and regenerate.**

`goosepix.py` is the shared drawing toolkit; treat it as a library and put
Pondping-specific drawing in `pondping_icon.py`.

| File | What |
|---|---|
| `pondping_icon.py` | The generator: scenes, the app icon, example variants, CLI |
| `goosepix.py` | The toolkit: goose geometry, palette, rasteriser, rim shading, outline, sprites, gradients |
| `out/AppIcon-1024.png`, `out/AppIcon-Dark-1024.png` | Render output, gitignored. The shipped copies are in `Pondping/Assets.xcassets/AppIcon.appiconset/` |
| `out/sheet.png` | Every variant masked like iOS at 256/120/60/40 px on dark and light backgrounds |

Only **Pillow** is needed. No numpy, no browser, no fonts (the sheet labels fall back to
Pillow's default font if DejaVu Sans isn't installed). Pillow is a tool for this script only,
not an app dependency, so keep it in a throwaway virtualenv rather than the system Python:

```bash
python3 -m venv /tmp/goosevenv && /tmp/goosevenv/bin/pip install pillow
```

## Run it

From the repo root, with `PY=/tmp/goosevenv/bin/python` and `PYTHONDONTWRITEBYTECODE=1` set
so no `__pycache__` lands in `docs/`:

```bash
$PY docs/logos/pondping_icon.py                          # out/AppIcon-1024.png, out/AppIcon-Dark-1024.png, out/sheet.png
$PY docs/logos/pondping_icon.py --variant bell           # a different variant as the day icon
$PY docs/logos/pondping_icon.py --dark-variant head      # a different variant as the dark icon
$PY docs/logos/pondping_icon.py --appiconset Pondping/Assets.xcassets/AppIcon.appiconset
$PY docs/logos/pondping_icon.py --check Pondping/Assets.xcassets/AppIcon.appiconset
```

- `--appiconset` writes `AppIcon-1024.png` (`--variant`, default `pondping`) into the iOS light
  slot and the Mac 512@2x slot, and `AppIcon-Dark-1024.png` (`--dark-variant`, default `night`)
  into the iOS dark slot. It edits the existing `Contents.json` rather than rewriting it, so
  the Mac entries survive (#30). Xcode derives every smaller size from the 1024s.
- The Mac has no dark app-icon slot, so it always shows the day icon.
- `--check` exits 1 if committed pixels differ from what the code draws. Given the
  `.appiconset` folder it checks both icons; given a single PNG it checks it against
  `--variant`. Run it after touching either the code or a PNG. It compares pixels, not bytes, so a Pillow upgrade that
  changes PNG compression won't trip it.

## How the style works

1. **Vector goose, pixel output.** The goose is a set of paths in a 256x256 design space
   (`goosepix.G`, facing right). They're flattened to polygons and rasterised **without
   anti-aliasing** straight onto a 64x64 canvas, so the pixels look hand-placed rather than shrunk.
2. **Scale up** nearest-neighbour x16 to 1024x1024. Never resample with smoothing.
3. **Framing.** A box `(ox, oy, sx, sy)` maps design space onto the canvas. `pond(cx)` draws
   the full goose at scale `.19` centred on x=`cx`, waterline at y=51.
4. **Shading.** A shape minus itself shifted by one pixel gives a 1px rim: highlight top-left,
   shadow bottom-right. The dark outline (`#120c1c`) is the silhouette grown by one pixel minus
   the silhouette. `blob()` does both for any shape you draw onto a mask.
5. **VGA backgrounds.** Hard-banded vertical gradients (`grad()`), no dithering. Distinct colour
   bands are the 256-colour look.
6. **Sprites.** Small props (the "!", the bell) are lists of strings, `.` = clear, letters =
   colour keys; `gp.sprite()` adds the 1px outline automatically.
7. **Deterministic.** Anything random uses a fixed `random.Random(seed)`. Same code, same pixels.

## Rules for the icon

- **No red notification badges or red circles in a corner.** They get confused with the real
  iOS badge. The notification cue is the speech bubble (with "!" or a bell).
- **Opaque, square, 1024x1024, no alpha.** iOS applies the rounded mask; keep important detail
  ~6 canvas pixels away from the corners (check `out/sheet.png`; the bubble sits inside
  that margin on purpose).
- **It has to read at 40px.** After any change, open `out/sheet.png` and check the 60 and 40
  px columns. Bold, solid shapes survive; fine detail (text, thin lines, tiny eyes) turns to mush.
- Keep the house palette (`gp.palette()`, `DAY`) so the goose stays the same character.

## Making a variation

Add a function that returns a 64x64 RGB canvas and register it in `VARIANTS`:

```python
def autumn():
    cv = pond(cx=24)                                            # or night_pond(), or your own scene
    speech(cv, 39, 4, 57, 19, [(42, 16), (48, 18), (46, 24)])   # bubble box + tail aimed at the beak
    gp.sprite(ImageDraw.Draw(cv), BANG, 47, 8, BANG_COLS, outline=hexc("ffffff"))
    return cv

VARIANTS = {..., "autumn": autumn}
```

Building blocks in `pondping_icon.py`:

| Helper | Use |
|---|---|
| `pond(cx)`, `night_pond(cx)` | Full scenes with the floating goose and ripple rings |
| `big_head(cv, S, ox, oy, eye)` | Close-up head crop (S ~.32-.38). Eyes: `open wide happy closed up angry x` |
| `speech(cv, x0, y0, x1, y1, tail)` | Speech bubble with a triangular tail |
| `BANG`, `ringing_bell(cv, x, y)` | Bubble contents |
| `ring(d, cx, cy, rx, ry, col, gaps)` | Broken pixel ripple ellipse |
| `blob(cv, draw, col, hi, lo)` | Any outlined, rim-shaded shape |
| `grad(cv, y0, y1, *hex)` | Banded VGA gradient |
| `gp.palette(**overrides)` | Goose colours, e.g. `gp.palette(body="7a4e2e")` for night |
| `gp.scarf(...)`, `gp.toque(...)` | Wardrobe (draw after the goose), e.g. a seasonal icon |

Variants: `pondping` (the day icon), `night` (the iOS dark-mode icon: same goose and bubble on
a night pond), and the examples `bell` (bell in the bubble) and `head` (close-up crop). There's
no tinted icon yet; iOS tints the day icon itself. A tinted one would be another slot with the
`tinted` appearance and another file in `write_appiconset`.

The Mac gets the same square image, and actool shrinks it for 16 and 32 pt, which a 64 px
pixel grid can't do crisply. If that matters later, an Icon Composer `.icon` built from a
separate background and goose layer is the fix.

To ship a new icon: render it, review `out/sheet.png`, then run with `--appiconset` and
commit the PNGs together with the code change.
