# Markdown limits: tables, previews and layout (#104)

The fourth security audit (2026-12-21) found five places where a small markdown body still cost far
more than its size. They extend the limits in `42-image-size-and-markdown-depth.md`. All were measured
on 2026-12-22 on macOS 27.3 the same way as there (`swiftc -O`, the system's Foundation and SwiftUI, the
app's own sources). Nothing was measured on an iPhone. **All five held, and all are fixed.**

## A byte order mark hid the quotes (F-714ea60e6b)

The parser skips one U+FEFF at the start of the body. `quotesTooDeep` (`containerColumns` since #120) took it for text and stopped
counting, so 16,000 `>` after it nested 16,000 deep again (gigabytes of memory at 32 KB). The check now
skips it too. A second mark, or one on a later line, is text to the parser, so those aren't skipped.
`parserSkipsOneByteOrderMark` fails if the parser changes its mind.

## Tables fill in their short rows (F-c12acf0c12)

The parser adds the missing cells to every short row, up to about 500,000 cells. They never reach the
`AttributedString`, but they're built first: 680 columns and 686 one-letter rows, **4 KB, took about
90 MB**.

`tablesTooLarge` runs before the parse and shows the body as plain text above **10,000 cells**. It's an
upper bound, not a table parser: each stretch of lines between blank ones counts as its widest line's
cells times its lines. Looking for real header and delimiter rows would be one more place to disagree
with Foundation's parser, which is what went wrong with the byte order mark and in #80. A full 10,000-cell
table is at least 20 KB, so real ones pass. It applies in the notification extension as well, since it's
in `blocks(from:)`.

## List rows parsed whole bodies on the main actor (F-5b75463d3c, F-a90e06fb59)

A row shows five lines at most, but each of a page's 500 rows parsed up to 32 KB. Both of the audit's
fixes were needed:

- **A row reads the first 1 KB** (`MessageRow.previewBytes`), plain bodies included. When that cuts the
  body, the text ends in "…", so VoiceOver, which reads all of it, says there's more. Search still covers
  the whole body, because it runs in the store.
- **Rows are built off the main actor** (`MessageListModel.rows`, now `MessageRow.rows`, which the menu bar
  extra uses too since #120). 1 KB alone isn't enough: 1 KB of
  nested lists takes about 10 ms, so a crafted page still adds up to seconds. The built rows are kept even
  when a newer load has overtaken this one, so a stream of arrivals can't keep a slow page from finishing.

**The notification extension still parses the whole body.** #92 settled that, and this doesn't reopen it.

## The detail laid out every block (X-aba64a1b07)

`MarkdownView`'s stacks and grids aren't lazy. Laying out the real view on a Mac:

| Views | Paragraphs | Table cells | List items | Code blocks |
|---|---|---|---|---|
| 1,000 | 0.22 s | 0.24 s | 0.48 s | 0.52 s |
| 5,000 | 1.13 s | 1.17 s | 2.51 s | 3.57 s |

One `Text` with 28 KB in it took 0.05 s. So a message that needs more than **1,000 texts**
(`maxDrawnTexts`, where a list item counts its marker and its paragraph) is drawn as one plain paragraph
of its source, with its links. A stock server's 4 KB body gets there only with one-letter paragraphs or
the like.

**Plain bodies had the same problem**, which the audit didn't list: `AlignedText.plainBlocks` makes a
block for every blank-line chunk once a body has columns. It goes through the same limit.

Lazy stacks weren't used, because nested ones don't stay lazy and a `Grid` has no lazy form that lines up
its columns.

## Still accepted

Opening a 32 KB body of nested lists parses all of it. This said about 0.4 s and hundreds of megabytes, which
assumed that lists stop at about 100 levels. They don't when they're nested over several lines: such a body
took 2.6 GB. Since #120 nothing nested past 40 columns is parsed, and the worst found is about 0.6 s and 120 MB
(`77-markdown-columns.md`). That's the detail, one message at a time, on the reader's tap, and #92 accepted it.

## Tests

`MarkdownLimitsTests`, named after the findings. The threat model gained **I18b** (table cells) and
**I18c** (previews and layout). I18a's wording didn't change: the byte order mark made the code fall short
of it.
