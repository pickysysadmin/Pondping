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

**The fix** (`AttachmentImageCache` in `AttachmentView.swift`):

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
run 32,001 components deep. **Lists don't go that deep**: the parser stops nesting at about 100
levels, which is 199 components with their items. Any list in a chain of quotes brings that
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

- **`maxQuoteMarkers = 100`, before the parse.** `quotesTooDeep` makes one pass over the bytes
  and counts each line's leading `>`, ignoring spaces and tabs. If any line has more than 100,
  the body skips the parse and shows as plain text, the same fallback as a body that won't
  parse. 100 matches the parser's own limit for lists. At 100 levels and 5,300 runs the whole
  render takes 0.19 s.
- **`maxDepth = 32`, in the walk.** A run's components are cut to the outermost 31 plus the
  innermost, which is the block that holds the text. Deeper containers fold into the deepest one
  kept. Only the kept components are copied, so a run costs 32, not its depth. Nothing deeper
  than 32 reaches the recursion or the views, which also covers lists at the parser's 199.

## Tests

`PondpingTests/DecodeLimitsTests.swift`, with each test named after its finding. With both
markdown caps switched off, the 32,000-quote test crashed the test host. The image tests cover
the header read, a size that can't be read, one row over the limit, and the limit being
inclusive through the same path the list uses.

Both limits are invariants in `THREAT-MODEL.md`, added with Eric's approval: **I16b** (the pixel
limit and one decode at a time) and **I18a** (the quote-marker check and the depth cut). Each rule
was broken once (a concurrent queue, no pixel check, no depth cut, no pre-parse check), and its
tagged tests failed. `peakConcurrentDecodes` exists so a test can see the queue.

## If it changes

- A new ImageIO format that streams doesn't matter, because the size check runs first.
- If Foundation's parser starts capping quote depth itself, `quotesTooDeep` becomes redundant
  but harmless. Re-measure with `String(repeating: ">", count: 32_000) + " word"`.
