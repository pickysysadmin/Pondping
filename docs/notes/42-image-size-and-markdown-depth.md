# Image pixel size and markdown nesting depth (#74)

The second security audit (2026-12-18) left two candidates whose outcome depended on how Apple's
frameworks behave on OS 27, which the source couldn't show. Both were measured on 2026-12-18 on
macOS 27.3 (a MacBook Air), with small `swiftc -O` programs linking the system's ImageIO and
Foundation. For the markdown walk, those programs also compiled Pondping's own
`MarkdownDocument.swift`. Xcode's `RunCodeSnippet` couldn't be used, because the scheme's Run
action builds Release (#17) and the snippet runner needs `-Onone`. The scheme was left as it is.
iOS shares ImageIO and swift-foundation's markdown parser with the Mac, and the unit suite ran on
the iPhone simulator as well, but nothing was measured on a physical iPhone.

**Both findings held, and both are fixed.**

## F-95eaf23e0b: ImageIO builds the full bitmap for some formats

The question was whether `CGImageSourceCreateThumbnailAtIndex` with
`kCGImageSourceThumbnailMaxPixelSize` decodes the whole image first. The test images were made
by hand: PNGs of zero rows, deflated as a stream, so a 30000×30000 file is 875 KB. The other
formats were written by ImageIO from an 8000×8000 bitmap. Each was decoded with
`AttachmentImageCache`'s exact options, and the peak memory footprint read from `time -l`.

| Image | On disk | 192 px thumbnail (list) | 2048 px (detail) |
|---|---|---|---|
| PNG, 8000×8000 RGBA | 249 KB | 12.5 MB | 115 MB |
| PNG, 20000×20000 RGBA (1.6 GB decoded) | 1.5 MB | 26.6 MB | 86 MB |
| PNG, 30000×30000 grey | 875 KB | 39.6 MB | 133 MB |
| **Interlaced PNG, 20000×20000 grey** | **389 KB** | **404 MB** | **413 MB** |
| **Interlaced PNG, 8000×8000 RGBA** | 1.1 MB | **261 MB** | |
| **BMP, 8000×8000** | 256 MB | **517 MB** | |
| JPEG / progressive JPEG / LZW TIFF / HEIC, 8000×8000 | 34 KB – 1 MB | 8 – 12 MB | |
| Only reading the properties, 30000×30000 PNG | | 8.5 MB | |

A plain PNG streams: ImageIO scales it down as the rows arrive. An interlaced PNG and a BMP don't,
because the whole bitmap is built and then scaled. An interlaced 30000×30000 RGBA PNG would need
3.6 GB, from a file of about 1 MB that downloads with no tap when it's on the server's file route
(I14). It's decoded each time its row is drawn. GIF and WebP weren't measured, since ImageIO
writes neither at that size.

**The fix** (`AttachmentImageCache` in `AttachmentView.swift`; since #105 the limits are in
`AttachmentImageLimits.swift` and also cover notification images):

- The pixel size is read with `CGImageSourceCopyPropertiesAtIndex` before any decode, in every
  format, since which formats stream is ImageIO's business and may change. Over
  **64 megapixels**, or a size it can't read (missing, not positive, or an overflowing product),
  the image isn't decoded. The view shows its placeholder, and a tap still opens Quick Look,
  which decodes out of process.
- 64 MP takes a 48 MP iPhone photo (8064×6048) and most panoramas, and caps one full decode near
  256 MB at 8 bits per channel. The audit suggested 100 MP, which allows 400 MB per decode. That's
  too much with the next point in mind.
- **Decodes run one at a time** on a serial queue. The list asks for every visible row's
  thumbnail at once, so a screen of images at the cap could otherwise need several full bitmaps
  at the same moment. Thumbnails are cached and an ordinary one takes a few milliseconds, so
  the queue costs little.

ImageIO reports *no* properties for a file whose data is too short for the size in its header.
A real attack file needs real compressed rows. The regression test builds an 8001×8000 PNG
(64 MB in memory, once) rather than rewriting a small file's header.

## O-002: one presentation level per `>`, and a recursive walk

Foundation's `AttributedString(markdown:)` returns one `PresentationIntent` component per `>`,
with no limit. 32,000 `>` before a word (the stored body's 32 KB cap, #71) parses in 6 ms into a
run 32,001 components deep. **Lists don't go that deep on one line**: the parser stops nesting at about 100
levels, which is 199 components with their items. (Corrected in #120: lists indented under one another
over several lines have no limit. See `77-markdown-columns.md`.) Any list in a chain of quotes brings that
limit back (`- > ` repeated gave 151). So only an unbroken chain of quotes gets through.

The parse itself was fine at every depth, even on a 512 KB stack. **Pondping's walk wasn't.**
`MarkdownDocument`'s `Node` tree, the recursive `MarkdownBlock` it builds (with its hashing and
`plainText`) and `MarkdownView` each take one call per level. In an optimised build:

| Thread stack | Overflowed at |
|---|---|
| 512 KB (Swift concurrency, the notification extension) | 700 levels (500 was fine) |
| 1 MB (the iPhone's main thread) | 2,000 |
| 8 MB (the Mac's main thread) | 32,000 |

So a 2 KB body, inside ntfy's default 4 KB message limit, crashed the app wherever it was
rendered, including the list row's preview. A second cost came from the parse: its time grows
with depth × inline runs, since every run carries its whole chain. A 32 KB body of 16,000 `>`
followed by `a *b* ` repeated took 1.36 s to parse, against 0.06 s for the same runs at depth 1.

**The fix** (`MarkdownDocument.swift`):

- **`maxQuoteMarkers = 100`, before the parse.** (Replaced in #120 by `maxContainerColumns = 40`, which
  counts lists too: `77-markdown-columns.md`.) `quotesTooDeep` makes one pass over the bytes
  and counts each line's leading `>`, ignoring spaces and tabs. If any line has more than 100,
  the body skips the parse and shows as plain text, the same fallback as a body that won't
  parse. 100 matches the parser's own limit for lists. At 100 levels and 5,300 runs the whole
  render takes 0.19 s.
- **`maxDepth = 32`, in the walk.** A run's components are cut to the outermost 31 plus the
  innermost, which is the block that holds the text. Deeper containers fold into the deepest one
  kept. Only the kept components are copied, so a run costs 32, not its depth. Nothing deeper
  than 32 reaches the recursion or the views, which also covers lists.

## Tests

`PondpingTests/DecodeLimitsTests.swift`, with each test named after its finding. With both
markdown caps switched off, the 32,000-quote test crashed the test host. The image tests cover
the header read, a size that can't be read, one row over the limit, and the limit being
inclusive through the same path the list uses.

Both limits are invariants in `THREAT-MODEL.md`, added with Eric's approval: **I16b** (the pixel
limit and one decode at a time) and **I18a** (the quote-marker check and the depth cut). Each rule
was broken once (a concurrent queue, no pixel check, no depth cut, no pre-parse check), and its
tagged tests failed. `peakConcurrentDecodes` exists so a test can see the queue.

## F-e26be38c5d: quotes behind a list marker (#80)

The third audit (2026-12-20) found that `quotesTooDeep` stopped counting at the first character
that wasn't `>`, a space or a tab, so a chain behind a list marker got past it. Measured on
2026-12-21 on macOS 27.3, the same way as above (`swiftc -O`, the system's Foundation,
`interpretedSyntax: .full`), with 16,000 `>` and then a word:

| Line opens with | Components | Quotes |
|---|---|---|
| nothing (a bare chain) | 16,001 | 16,000 |
| `- `, `* `, `+ `, `1. `, `1) ` | 16,003 | 16,000 |
| `- * + ` (nested lists), `- - - ` | 16,007 | 16,000 |
| `> - ` (a quote, a list, then the chain) | 16,004 | 16,001 |
| `[^a]: ` (a GFM footnote definition) | **1** | 0 |
| `- [ ] ` (a task item) | 3 | 0 |

**The finding held.** Inside a list item, Foundation nests one quote per `>` with no limit, as it
does for a bare chain. The parser's limit of about 100 applies only to lists nested on one line. A footnote
definition doesn't open a container on OS 27: the whole line is one paragraph (a footnote
reference before the definition made no difference). So the audit's second form isn't a way in,
and the fix doesn't try to parse `[^label]:`.

Time and **peak memory** for a 32 KB body (the chain, then `a *b* ` repeated), from `time -l`:

| Body | Runs | Parse | Peak footprint |
|---|---|---|---|
| depth 1 | 10,664 | 0.07 s | 14 MB |
| 100 `>` (the cap), bare or behind `- ` | 10,632 | 0.09–0.10 s | 69–71 MB |
| 16,000 `>` behind `- ` | 5,332 | 1.28 s | **2.86 GB** |
| 16,000 `>`, bare (already caught by #74) | 5,332 | 1.35 s | 2.86 GB |
| `[^a]: ` + 16,000 `>` | 5,330 | 0.03 s | 8 MB |

Memory is the bigger cost: every run carries its whole chain of components. #74 measured only
time. 2.9 GB would get the notification extension killed at once, and could get the app killed
on an iPhone.

**The fix** (`quotesTooDeep`, replaced in #120): the line prefix now runs through spaces, tabs and every byte of a
list marker (`-`, `*`, `+`, digits, `.`, `)`), in any order, and every `>` among them counts.
That covers `- >>>`, `> - >>>`, nested lists and ordered items without parsing marker syntax
exactly. It overcounts a `>` after something that isn't a real marker (`-->`, `12>`), which only
matters past 100 of them, and that line still shows every word as plain text. I18a's wording,
"a line opening with more than 100 `>`", already covers this: the count is now what the parser
treats as the line's opening. `DecodeLimitsTests` has `F-e26be38c5d` tests, tagged I18a, which
failed with the old check.

**The cap itself in the extension** was left open here, and settled in #92, below.

## Markdown memory in the notification extension: accepted (#92)

**Decision (Eric, 2026-12-21): accepted risk. No code change, and I18a stays as it is.**

**Updated in #120 (2026-12-23):** the table below assumed lists stop at about 100 levels, but over several
lines they don't, and a 4 KB body reached about 100 MB. A body that nests past 40 columns is no longer
parsed, so the worst found is 17 MB at 4 KB and about 120 MB at 32 KB. The extension still parses the
whole body, which Eric confirmed. See `77-markdown-columns.md`.

The extension parses the whole markdown body to make the notification's plain text
(`PushNotificationContent.plainBody`). #92 asked whether a body at the 100-quote cap could push it
past its memory limit, usually quoted near 24 MB. Measured on 2026-12-21 on macOS 27.3: the real
`MarkdownDocument.plainText(from:)`, `swiftc -O`, one body per process, peak footprint from
`MemoryFootprint`. About 2 MB of each figure is the test program itself.

| Body, cut to | 32 KB | 4 KB | 2 KB | 1 KB |
|---|---|---|---|---|
| 100 `>`, then `a *b* ` repeated (the issue's) | 68 MB | 10.5 MB | 6.4 MB | 4.3 MB |
| 100 `>`, then `a` lines | 198 MB | 26 MB | 14 MB | 8 MB |
| **98 `- `, then `a` lines** | **379 MB** | **48 MB** | 24 MB | 12 MB |
| No nesting, `a` lines | 36 MB | 6.5 MB | 4.4 MB | 3.3 MB |
| Ordinary markdown (headings, lists, links) | 8 MB | 3.1 MB | 2.6 MB | 2.5 MB |

**Nested lists are worse than quotes**, and I18a's quote count doesn't see them. The parser stops
lists on one line near 100 levels, but each level is two components, and a soft line break makes two runs out
of two bytes. So a publisher within ntfy's default 4 KB limit could probably do it, not only a
hostile server. That the system then ends the extension is an inference from these numbers: it
hasn't been tried on a device. The worst the limits now allow took 6.8 MB on an iPad
(#131, `17-extension-memory.md`).

Why it's accepted:

- The likely cost is that one crafted notification shows the relay's generic text. Nothing leaks,
  and the message is stored before the body is parsed, so the app should still have it. Anyone who
  can publish to a topic can do more by spamming it.
- Ordinary markdown is nowhere near the limit.
- The fix has a cost for real messages. A 4 KB prefix isn't enough. It would take about 1 KB, which
  cuts every long markdown notification at about 150 words. Lowering `maxQuoteMarkers` doesn't
  help, because it doesn't count lists.
- ntfy's Android app has no guard either. Its source (`9161edc`, 2026-12-19) hands the whole body to
  Markwon 4.6.2 for the notification and the list, with no length or nesting check of its own. It
  does that in the app's process, which normally has far more memory than an iOS extension. Its
  behaviour on such a body wasn't tested.

The app parses the full body too, so a 32 KB body from a hostile server could briefly take about
380 MB there. That's accepted along with this. (About 120 MB since #120.)

**Revisit if** Settings → About → Last Push Memory goes above about 12 MB, or real notifications
start showing the generic text. The fix would then be parsing only the first 1 KB in `plainBody`.

## If it changes

- A new ImageIO format that streams doesn't matter, because the size check runs first.
- If Foundation's parser starts capping depth itself, `containerColumns` becomes redundant
  but harmless. Re-measure with `String(repeating: ">", count: 32_000) + " word"`.
- If Foundation starts parsing GFM footnote definitions as containers, re-measure with
  `"[^a]: " + String(repeating: ">", count: 16_000) + " word"`. If it nests, `containerColumns`
  must skip `[^label]:` as well.
