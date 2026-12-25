# One limit on how far in markdown can nest (#120)

The fifth security audit (2026-12-23) found a third way to nest markdown deeper than the checks before
the parse allowed. This replaces those checks for depth with one limit that holds whatever the markers
are. Notes 42 and 65 have the history.

## Lists nest without limit over several lines (F-8a401b4bd5)

Notes 42 and 65 said the parser stops lists at about 100 levels. **That's true only of the markers on one
line.** Lists indented under one another over several lines keep nesting, and nothing counted them. Every
inline run carries its whole chain of components, so memory grows with depth × runs.

Peak memory of `MarkdownDocument.plainText(from:)`, measured on 2026-12-23 on macOS 27.3 as in note 42
(`swiftc -O`, one body per process). Each body ends in one-letter lines:

| Body | 4 KB | 32 KB |
|---|---|---|
| Before: lists nested over lines | 103 MB | **2.6 GB**, 1.9 s |
| At the limit: 20 lists | 17 MB | 121 MB, 0.6 s |
| At the limit: 40 quotes | 16 MB | 116 MB |
| No nesting | 6 MB | 35 MB |

The issue's figures for before (50 MB and 988 MB) came from a body with other text after the lists.

In the app, a Debug build on the iPhone 17 simulator (iOS 27.3), with a 32 KB body from a local ntfy
server with a raised message size limit: opening it took about 30 s and the app peaked at **11 GB**, and
again at the next launch, which restores the open message. With the limit it opens at once, and the app
peaks at 86 MB (106 MB when restored). The worst body still parsed, 20 lists, peaks at 381 MB in that build. The simulator doesn't
enforce an iPhone's memory limit, and none of this was run on a device.

## The limit

**A container can't open without using up columns on its own line.** For one to open inside another, the
outer one's marker or indentation has to come first on that line. A quote takes a column and is one
component; a list takes two, the marker and the space after it, and is two (the list and its item). So the
furthest column a marker sits at bounds the depth, for quotes, lists and any mix, on one line or over many.

`MarkdownDocument.containerColumns` finds that column, and a body past **40** (`maxContainerColumns`) is
shown as plain text: more than 20 nested bullets, 10 when indented with tabs, or 40 quotes. It replaces
`quotesTooDeep` and its 100. `maxDepth` (32, for the walk and the views) and `tablesTooLarge` (width) stay.

Earlier checks predicted what the parser nests, and each audit found a case they didn't. This one is
checked against the parser itself: `columnsBoundTheParsersDepth` parses 20,000 random bodies and fails if
any text is nested deeper than the columns counted. A million more, run by hand, found none.

### What counts as a column

The issue proposed counting every line's whole prefix: spaces, tabs, digits and every marker byte. That
would have turned ordinary messages into plain text, so two things don't count:

- **Indentation with no marker after it.** It opens nothing, so the text can't be deeper than the marker
  lines above it. Code indented 60 columns and right-aligned text keep their formatting.
- **A list marker with no space, tab or line end after it**, which the parser doesn't accept. Otherwise a
  rule of 80 dashes, a heading's underline or `12.5` at the start of a row of numbers would count.

Tabs run to the next multiple of four, as in CommonMark, not a flat 4.

**Fenced code isn't left out.** Skipping it means agreeing with the parser about where a fence opens and
closes, and a disagreement would hide a list. The cost is a message with a line in a code block that has
`- `, `* `, `1. ` or `>` more than 38 or so columns in. A rule written `- - - -` past 40 columns costs its
message the formatting too. Both still show every word.

A body that falls back to plain text now keeps its links in the detail, as a plain body does.

## The notification extension

It still parses the whole body, as #92 decided. Eric confirmed that on 2026-12-23: the limit brings the
worst 4 KB body found from about 100 MB to 17 MB, and parsing only 1 KB would shorten real notifications.

## One way to build a row (F-1263c9d22d)

The menu bar extra built ten `MessageRow`s on the main actor at every reload, each up to 1 KB of markdown.
#104 had moved the message list's off it and left the menu bar. The function is now
`MessageRow.rows(for:reusing:)`: `@concurrent`, with a cache each model keeps. It's the only place the app
may make a row, and `scripts/check-decisions.sh` fails on any other. The message page made one too, on every
draw, for its title and tags; it now uses `MessageRow.title(of:tags:)`, which parses nothing.

Because `MenuBarModel.load` now waits while its rows are built, a load overtaken by a newer one drops its
result, as the list's does.

## Links as accessibility actions (F-4d25c7af40)

On the Mac each text offers its first **50** links as VoiceOver actions (`LinkAccessibilityActions.maxLinks`).
Measured on a Mac in a small SwiftUI program, one text with 4,000 links (a 32 KB body): SwiftUI builds the
actions only when something reads the accessibility tree, and that took 1.5 s with all of them and 0.6 s
with 50. The rest is SwiftUI's own element for each link.

The limit is for each text, so links spread over many paragraphs still add up: 4,000 over 1,000 paragraphs
took 1.6 s. That's accepted, since it's linear, bounded by the 32 KB a body can hold, and only happens with
an assistive app running.

**Left for #127:** the links themselves cost more than the actions. Laying out one `Text` with 4,000 links
took 1.4 s with no actions at all, and grew with the square of the count (1,000 took 0.11 s). The same
4,000 runs in bold took 0.09 s. **Done in #132:** a message offers its first 1,000 links
(`85-performance-sweep.md`).

## Tests

`MarkdownLimitsTests`, `DecodeLimitsTests` and `MenuBarTests`, named after the findings. Each failed with
its fix undone. I18a and I18c in `THREAT-MODEL.md` changed.

If `columnsBoundTheParsersDepth` fails after an OS update, the parser opens a container the count doesn't
see. The failure prints the body.
