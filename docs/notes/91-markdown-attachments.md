# Markdown that arrives as a file (#147)

Written 2026-12-30. A long ChangeDetection.io alert came as a `.txt` attachment, and Open showed Apprise's
escapes: `https://www\.example\.com had a change\.`

## Why it's a file

- **Apprise** (2.4.0, which ChangeDetection.io pins) uploads a message whose JSON is over 8,000 bytes as
  `<uuid>.txt`: the title as it is, a newline, then the escaped body. It still sends `X-Markdown: yes`.
- **ntfy** does the same with a body over its message size limit, as `attachment.txt`.

Either way ntfy names the file's type from its bytes, `text/plain`, and writes "You received a file: <name>" as the
message. The message keeps `content_type: text/markdown`, so that's the only sign that the file is markdown. #31
fixed the escapes in message bodies, but Open handed every file to Quick Look, which shows text as it is.

## What Open does now

A markdown file opens on a page of Pondping's own (`AttachmentTextView`), parsed and drawn like a message body
(`06-messages.md`), columns included. Share still gives the original file, and everything else still opens in
Quick Look.

A file is markdown (`AttachmentMarkdown.isMarkdown`) when:

- its type is `text/markdown`, or its name ends in `.md` or `.markdown`; or
- it's plain text, the message is markdown, and the message is empty or ntfy's own "You received a file: …".

**A caption means the file isn't the message.** With `**Build failed.**` and `build.log`, the header is about the
caption, and the log's `*` and `#` are literal.

**The escapes aren't looked for.** Guessing markdown from backslashes would change files that hold real ones, and
the header already says it.

**Render Markdown off** (Settings) sends these to Quick Look too.

## The limit

64 KB, twice a stored body. Over that, or if the file isn't UTF-8, it opens in Quick Look. Parsing on macOS 27.3,
measured as in `42-image-size-and-markdown-depth.md`:

| File | 32 KB | 64 KB | 128 KB |
|---|---|---|---|
| Worst found (20 nested lists) | 0.6 s, 126 MB | 1.2 s, 248 MB | 2.4 s, 491 MB |
| A ChangeDetection.io alert | 0.06 s, 11 MB | 0.1 s, 14 MB | 0.2 s, 21 MB |

It's off the main actor, one file at a time, on a tap. The rest of a body's limits apply (`drawnBlocks`).
Threat model: I18d.

## Tests

`AttachmentMarkdownTests`, and `AttachmentTests.testMarkdownFileOpensDrawn` (UI) with the fixture's `fx0m9`.
