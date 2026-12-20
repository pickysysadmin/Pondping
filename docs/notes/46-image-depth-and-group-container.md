# Image channel depth and the macOS App Group container (#87)

The third security audit (2026-12-20) left two candidates whose outcome depended on how Apple's
platforms behave on OS 27. Both were checked on 2026-12-20 on macOS 27.3 (a MacBook Air with 16 GB
of memory). As in #74 (`42-image-size-and-markdown-depth.md`), the image measurements used small
`swiftc -O` programs linking the system's ImageIO, with `AttachmentImageCache`'s exact options,
and read the peak memory footprint from `time -l`. iOS shares ImageIO with the Mac, and nothing
was measured on a physical iPhone. The fix keeps every format at the budget #74 already accepted,
so a device run would only confirm a number the cap no longer allows.

## O-001: ImageIO keeps the file's channel depth (held, fixed)

#74's cap counted width × height only. An image under 64 megapixels could still cost more than
the 256 MB that cap was meant to allow, because the full bitmap ImageIO builds before scaling
keeps the file's bits per channel. All 8000×8000 (64 MP, inside the old cap), RGBA unless noted:

| Image | On disk | Header depth | 192 px (list) | 2048 px (detail) |
|---|---|---|---|---|
| Interlaced PNG, 8-bit | 1.2 MB | 8 | 248 MB | 280 MB |
| **Interlaced PNG, 16-bit** | 2.3 MB | 16 | **493 MB** | **556 MB** |
| Interlaced PNG, 16-bit grey | 0.6 MB | 16 | 125 MB | 141 MB |
| PNG, 16-bit (not interlaced) | 2.3 MB | 16 | 20 MB | 215 MB |
| TIFF, 16-bit, LZW | 7.4 MB | 16 | 12 MB | 190 MB |
| **TIFF, 32-bit float, LZW** | 21 MB | 32 | **982 MB** | **1.1 GB** |
| TIFF, 16-bit half float | 512 MB | 16 | 12 MB | |
| **OpenEXR, 16-bit half float** | 0.6 MB | 16 | **511 MB** | |
| **OpenEXR, 32-bit float** | 1.2 MB | 32 | **1.0 GB** | |

The images that build the whole bitmap (interlaced PNG, EXR, float TIFF) cost about width ×
height × 4 channels × bytes per channel. A 1 MB EXR reached 1 GB for a 192-pixel thumbnail. Grey
keeps one channel, so it costs less than the formula says. JPEG, HEIC, GIF and BMP all report a
depth of 8.

**The fix** (`AttachmentImageCache` in `AttachmentView.swift`): the limit is now on 8-bit-equivalent
pixels. `decodeWeight` is width × height × `bytesPerChannel`, where `bytesPerChannel` comes from
the header's `kCGImagePropertyDepth`: 1–8 bits count 1, 9–16 count 2 and 17–32 count 4, which is
the channel CoreGraphics builds. `maxPixels` stays 64,000,000, so every format is held near
256 MB. In practice:

- An 8-bit image keeps the 64 MP limit, so a 48 MP iPhone photo still draws.
- A 16-bit or half-float image is limited to 32 MP, and a 32-bit float image to 16 MP. A 48 MP
  ProRAW-sized 16-bit image now shows the placeholder, and a tap opens it in Quick Look, out of
  process.
- A header with no depth counts as 4 bytes, since a guess has to be the costly one. Past 32 bits,
  or an overflowing product, nothing is decoded.
- The weighting assumes four channels, so it overcounts grey, which errs on the safe side.

`DecodeLimitsTests.depthWeighsAgainstLimit` builds 8-bit and 16-bit PNGs and a 32-bit float TIFF
of 300×200. Each is refused one under its weight and drawn at it, through the list's own path.
With the weighting removed (`accepts` back on `pixelCount`), the test failed.
The test carries `// THREAT-MODEL I16b`, and I16b now states the weighted count.

## The App Group container on macOS

**The question:** can a non-sandboxed app from another team write
`~/Library/Group Containers/group.ca.pickysysadmin.Pondping`, and with it the critical-alert
opt-in in the group's preferences, without the reader's consent?

**The direct file write is refused.** From a non-sandboxed process (Claude Code's shell, under
iTerm2, which has no Full Disk Access), both a listing of the container and a `touch` inside it
failed with "Operation not permitted", outside Claude Code's own sandbox too, with no prompt. That
is macOS's App Group container protection (since macOS 15), and it applied to 157 of the 159
group containers on the machine. A reader who grants an app Full Disk Access, or answers the
system's "access data from other apps" prompt, consents to it as the device owner (P7).

**The preferences route goes elsewhere.** The same unentitled process ran
`defaults write group.ca.pickysysadmin.Pondping issue87probe -string x`. cfprefsd wrote it to
`~/Library/Preferences/group.ca.pickysysadmin.Pondping.plist`, a plain domain outside the
container. Then a throwaway test in the signed, sandboxed Mac test host (which has the group
entitlement) read `UserDefaults(suiteName: "group.ca.pickysysadmin.Pondping")` while the probe
was there. Its container was `~/Library/Group Containers/group.ca.pickysysadmin.Pondping`, and
the probe key read as nil. The key, the test and the leftover plist were removed afterwards.

**No finding.** Another app can't reach the critical-alert opt-in through the file or through
`defaults` without the reader's consent, so nothing changed in how loud a notification is. The
test couldn't stay in the suite, since it needs a second, unentitled process to write the key.

## If it changes

- If a future macOS drops App Group container protection for non-sandboxed apps, or cfprefsd
  starts routing an unentitled writer's group suite into the container, repeat both checks above.
  The opt-in already fails closed when it's unreadable, but a writable one would let another app
  add a topic, against rule 1 of `13-critical-alerts.md`.
- I16b was reworded to the weighted count with Eric's approval (2026-12-20), and its "Enforced:"
  pointers now include `bytesPerChannel` and `decodeWeight`. With the old wording a regression to
  a plain pixel count would have broken no stated rule, so the test pinning it could have looked
  over-strict.
