# Message list, detail and markdown (#7)

These decisions were made on 2026-11-26 while replacing Pane 2's stand-in.

## What's there

| File | Contents |
|------|----------|
| `Features/Messages/MessageListModel.swift` | `MessageListModel` (load, filter, debounced search, sticky message, toggle read, mark all read), `MessageGroup` and `MessageGrouping`. Adapted from Pondscroll's `ArticleListModel` and `ArticleGroup` |
| `Features/Messages/MessageListView.swift` | Pane 2: header, date groups, rows, swipe and context menu, the bottom bar, empty states. `PriorityBadge` |
| `Features/Messages/MessageDetailView.swift` | The detail: header, body, click URL, action buttons, the attachment slot, Copy and Mark as Read/Unread. `Clipboard` |
| `Features/Messages/MarkdownDocument.swift` | The markdown parse: `MarkdownBlock`, `MarkdownListItem`, `MarkdownDocument.blocks(from:)` and `plainText(_:)` |
| `Features/Messages/MarkdownView.swift` | Draws the block tree |
| `Features/Messages/MessageText.swift` | `EmojiTags`, `PlainText.linkified`, `MessageRow` (what a row shows, computed once per load), and `HTTPActionRequest` / `NtfyAction.isShown` |
| `Resources/EmojiAliases.json` | gemoji's `alias → emoji` table (1,855 entries, 41 KB) |

`MessageQuery` gained `searchText`, `ReadingSession` gained `openMessageID`, and
`SidebarModel` keeps a `topicsByID` map for the rows' topic names.

## Markdown: Foundation's parser and a block tree, no dependency

The issue asked for a dependency-free renderer first. It's enough, so there's no package.

- `AttributedString(markdown:, interpretedSyntax: .full)` is CommonMark with GitHub's
  tables and strikethrough. Each run carries a `presentationIntent`, which is the run's
  path of blocks from innermost to outermost, each with a stable `identity`.
- **Foundation puts no newline between blocks.** `## Summary\n\nAll done` parses to
  the characters `SummaryAll done`. A single `Text` also ignores `presentationIntent`,
  so it would run every heading, list item and code block together.
- So `MarkdownDocument` walks the runs outermost-first and folds them into a tree by
  identity: a run whose identity matches the last child at a level joins that child.
  The result is a `MarkdownBlock` tree (heading, paragraph, code, quote, list,
  rule, table). `MarkdownView` draws each block as its own SwiftUI view.
- Inline styles stay as `AttributedString`, which `Text` already draws: emphasis,
  strong, inline code, strikethrough and links. Links open through `openURL`.

**Trade-offs:**

- **Selection stops at a block's edge.** `.textSelection(.enabled)` works per `Text`,
  and SwiftUI can't extend one selection across views. The toolbar's Copy button
  copies the whole title and body for that reason.
- **No syntax highlighting** in code blocks. The language hint is kept in the model for
  later.
- **Soft line breaks are line breaks (#29).** CommonMark renders a single newline as
  a space, and this note first claimed ntfy's web app did too. It doesn't: it draws
  markdown inside `white-space: pre-line` (`web/src/components/Notifications.jsx`), so
  one fact per line stays one per line, and publishers such as server-login alerts
  rely on it. `MarkdownDocument.keepSoftBreak` turns Foundation's `.softBreak` run
  (a `" "`) into a `"\n"` tagged `.lineBreak`. Code blocks and hard breaks don't
  change. Row previews still flatten every newline, and push banners now keep them,
  the same as plain-text bodies. Checked on an iPhone on 2026-12-01 against the
  login alert from the issue: one line per field, matching the web app.
- **HTML in markdown is shown as text**, because Foundation doesn't interpret it.
  That's the safe answer anyway.
- Pondscroll renders articles in a web view. A web view for a two-line notification
  would cost a process and a layout pass per message, and would mean sanitising
  publisher HTML. The native path is cheaper and can't run script.

**Images are never fetched.** A markdown image is a URL the publisher chose, and
loading it tells that host when the message was read. The alt text stays as a link to
the image (or the URL itself if there's no alt text), so the reader can open it
deliberately. Message `icon` URLs aren't fetched either, as #5 decided.

**When markdown is rendered:** only when the message is `text/markdown`
(`Message.isMarkdown`). Everything else is plain text, with its URLs linked by
`NSDataDetector`, so a publisher's literal `*` or `#` survives. The issue also
mentioned a per-topic "always render markdown" setting. That needs a new
`Subscription` column, which means a V2 schema with a migration stage, and a toggle in
the topic menu, so it was **deferred**. It's noted on #9.

## Escaped bodies and aligned columns (#31)

**Apprise escapes every syntax character.** Its `text_to_markdown`
(`apprise/conversion/format.py`) backslash-escapes `\ _ * [ ] ( ) ~ \` < > # + = | { } . ! -`
everywhere, and `&` before an entity, so ChangeDetection.io's plain text arrives as
`https://www\.example\.com/a\-b\.html had a change\.` with `content_type: text/markdown`.
CommonMark drops those backslashes everywhere except in one place:

- **Bare `scheme://` URLs kept their backslashes and lost their link.** cmark-gfm's
  autolink extension, which Foundation uses, takes the URL's raw text before escapes
  are processed. The URL that makes isn't valid, so Foundation keeps the raw text
  and no link. When the host has no dot (`http://nas/a\-b`), it does link it, with
  the backslash percent-encoded as `%5C`. ntfy's web app uses plain remark
  (CommonMark, without GFM) and shows these URLs cleanly.
- **Escaped `www.` URLs** got their text right but no link.
- `MarkdownDocument.repairBareURLs` fixes both after parsing, so nothing else about
  the parse changes. In a run that isn't code, it unescapes inside each bare URL,
  then links URLs written with a scheme or `www.` using `NSDataDetector`, the same
  way a plain body is linked. A linked run is only redone when it's a bare URL with a
  backslash in it. A `[text](url)` link's text has already had its escapes processed,
  so the publisher's links are never touched. Bare URLs are found by `BareURL`, a
  linear scan that replaced a regex that backtracked quadratically
  (#47, `28-markdown-backtracking.md`).
- **One spec difference, on purpose.** Inside an angle-bracket autolink
  (`<https://x/\*>`), CommonMark keeps a literal backslash. After parsing, that can't
  be told apart from a bare autolink, so it's unescaped too. Apprise escapes `<`, so it
  never sends one, and a backslash meant literally inside a URL is rare.
- Previews (`MessageRow`, push banners) call `plainText(from:)`, which unescapes but
  skips the detector: they show no links, and the extension's memory is tight (#17).

**How it was checked.** A sweep run on 2026-12-13 found the bug and checked the fix.
It wasn't committed, because it used npm and downloaded spec files, and the repo has
no dependencies.

- All 1,324 examples from the CommonMark 0.31.2 and GFM specs, run through
  `MarkdownDocument`, comparing visible text with each spec's expected HTML.
- 468 plain-text cases escaped with Apprise's own regex, compared with the original
  and with micromark, the parser behind ntfy's web app. These cover every ASCII
  punctuation character in URLs, `www.` links, emails, paths and words, plus lines
  that look like headings, lists, quotes, rules, tables, entities, tabs and indents.
- One message sent through the real Apprise to ntfy: the escaping matched.

Before the fix, all 164 failures were bare URLs. After it, everything round-trips
except the case below. The rest of the spec differences are expected: raw HTML shown as
text, `[ ]` task-list markers kept as text, and two cases of old cmark behaviour (`*£*`
as emphasis, and `&#87654321;` as U+FFFD). `EscapedMarkdownTests` keeps the cases that
matter.

**Left alone:** a line that starts with four spaces or a tab after a blank line is
an indented code block, so its escapes show (`four\-space`). ntfy's web app does the
same, and it's what CommonMark says.

**An image with no alt text** came out as U+FFFC, which `Text` draws as a box. It now
shows the image's URL, as the note above always meant it to.

**Aligned columns.** HTML-to-text tools keep a table as tabs or runs of spaces
(`(changed)\tDecember 1, 2026\tDownload`). In a proportional font that wraps, the
columns land anywhere. `AlignedText` handles it:

- A paragraph where **two or more lines** have a tab, or three spaces in a row,
  *between words* becomes `.aligned`. Indentation, trailing spaces and two spaces
  after a full stop don't count.
- `.aligned` is drawn in the code font, without code's panel, and scrolls sideways
  instead of wrapping. Tabs expand to stops of eight, because `Text` draws a tab as
  a fixed gap that doesn't line up.
- Plain bodies get the same treatment (`AlignedText.plainBlocks`). A body without
  columns is still one paragraph, drawn as before. A body with columns is split at
  blank lines, so only the aligned chunks change font.

## The list

- **Copied from Pondscroll:** the header (title, count, inline search field), the
  uppercase date groups (`TODAY`, `YESTERDAY`, `MONDAY, JULY 13, 2026`) with one
  formatter per list, the shared row insets, the glass bottom bar, the
  `List(selection:)` on macOS only, the load token, the debounced search, and the
  sticky message.
- **Rows:** the topic (Unread view only), the priority badge, the time, then the
  headline (emoji tags in front of the title), a two-line body preview and the other
  tags, after a grey tag icon (`MessageTags`, 1.0.1; an SF Symbol and not 🏷️, which would look like one of
  the message's own emoji tags). A message with no title uses its body as the headline, as ntfy's apps do.
  `MessageRow` works these out once per load, because a markdown preview means a
  parse, and a list redraws often.
- **Priority:** a badge only for priorities other than the default 3. ‼ (red) for 5,
  ! (orange) for 4, and a down arrow for 2 and 1. `Palette.urgent` and `Palette.high`
  are the system red and orange.
- **Emoji tags:** gemoji's alias table, the one ntfy-ios ships as
  `ntfy/Assets/emojis.json`, cut down to `alias → emoji`. It's matched case-insensitively.
- **Search:** the bar's magnifying glass opens a field in the list header, as in
  Pondscroll. The issue said `.searchable`. Pondscroll is the model for layout, and
  `.searchable` would put a second search UI in the navigation bar on iOS and the
  toolbar on the Mac. Matching ignores case and diacritics and covers the title, the
  body and the tags (#146), within the selected scope. A tag matches as the publisher sent it, so `warning`
  finds a message that shows ⚠️. The emoji itself matches too (`EmojiTags.aliases`), since it's what the
  reader sees; it has to be the whole search, not part of one. The store filters in memory after the scope and
  read predicate (an optional `title` in a `#Predicate` is something SwiftData has
  failed to translate at run time), and applies the limit after the search.
- **Unread/All** is a segmented picker in the bar, not Pondscroll's two icon buttons,
  so the control #5's tests use (`messages.filter`) stays. The filter moved from
  `RootView`'s state into `MessageListModel`, which reads it from the session at init,
  so the first load already uses it (Pondscroll's reason).
- **Mark all read** asks first. Its cutoff is the newest message in the scope when the
  list last loaded, never `.now` (#4), taken for each topic since #83. It also **clears the sticky message**: the
  sticky row is a last chance to mark one message unread, and "mark everything read"
  means the reader is done, so Unread should be empty.
- **The confirmation hangs off the bar's mark-all button** (#35, 2026-12-04). It was on
  the list, and a dialog's popover points at the view it's attached to, so on the iPhone
  and iPad it came up mid-screen, pointing at the first row. On the button it's a popover
  just above the bar, with its arrow on the button. On the Mac it's the system's
  alert-style dialog centred over the window, wherever it's attached, which is the
  platform's convention for a confirmation (seen on 2026-12-04). The menu
  bar's Mark All (⌘K, #16) sets the same flag, and the bar is on screen whenever the list
  is. Checked by hand on the iPhone 17 simulator with the device-interaction skill on
  2026-12-04: the popover's bottom edge meets the button's top edge with the arrow on
  it, a tap outside dismisses it without reaching the row underneath, and confirming
  empties Unread and disables the button.
- **The font button** is in the bar, disabled, until #9 gives it something to open.
- **Reloads:** sync's `didChangeStore` now reloads the list after the sidebar, so
  messages that arrive, are deleted or are cleared show up in both panes. The list also
  has `.refreshable { sync.refresh() }` and regroups on `scenePhase == .active` (for
  a list left open past midnight).

**Pane 2 loads once per view instance**, not once per model. Sync reloads the model in
the background, so the model's `hasLoaded` could be true before Pane 2 appeared. The
UI-test fixture seeds the store directly while sync starts alongside it, and an iPhone
tapped Unread mid-seed and showed "27 unread" for 38. The view's own `hasLoadedHere`
fixes that, and the seed now reloads the sidebar and the list when it finishes. A pop
back from the detail keeps the view instance, so it still doesn't load twice.

## The detail

- The detail stack has a `path: [MessageID]`, owned by `RootView`. Pondscroll's
  `restoringScope` token and `pendingMessageID` are back, as #5 said they would be.
  `ReadingSession.openMessageID` is written from `path`, and a cold launch restores
  the scope and then the open message. A message gone since then is forgotten.
  **There's no restore without a stored scope**, because at the launch state a waiting
  message would be pushed onto whichever topic the reader chose next.
- **Opening marks read.** The list keeps the message as the sticky row.
- **Deleted while open (#6):** the detail reloads whenever the list's `revision`
  changes (every list load), and if the message is gone it pops itself.
- **Click URL:** a bordered button showing the host.
- **Actions:**
  - `view` opens its URL.
  - `copy` copies its value.
  - `http` **asks first**, in the app's own sheet (#122, `56-http-action-confirmation.md`),
    showing the path, the label, the method and where it goes. It's sent with an ephemeral `URLSession`, with the publisher's
    method (POST by default), headers and body, and **never the server's
    credentials**. Only `http` and `https` URLs are sent. The result shows under the
    buttons. This is the only new way the app sends anything off the device, and it
    only happens when the reader taps and then confirms. Since #50 a redirect is
    followed only on the confirmed scheme, host and port (`30-redirects.md`).
  - `broadcast` (Android-only) and unknown kinds get no button.
- **The attachment slot** shows the name and size, without fetching anything. #10
  fills it.
- Its fonts are new `ListTypography` roles (`detailTitle`, `detailBody`,
  `detailCode`, `detailHeading(level:)`), so the detail follows the list's size until
  #9 decides whether it gets its own setting, as Pondscroll's reader has.

## Tests

- `MarkdownDocumentTests` covers the acceptance criteria (headings, nested lists, code,
  links), plus inline styles, autolinks in lists, images, quotes, rules, tables, the
  preview text and degenerate input.
- `MessageTextTests` covers the emoji table, tag splitting, rows, linkified plain text,
  action requests and confirmation, copy text, and date groups.
- `MessageListModelTests` covers the filter and its persistence, the sticky message,
  search, toggle, the mark-all cutoff, sticky clearing, and the revision.
  `MessageSearchStoreTests` checks that the limit applies after the search.
- `ReadingSessionTests` round-trips the open message and rejects garbage.
- `MessageFlowTests` (UI) opens a message (read on open, still listed when you come
  back), toggles All and Unread, and marks all read through the confirmation. It's
  green on iPhone and iPad. Since #35 it also checks that the confirmation sits in the
  lower half of the window, by the button (not on the Mac), and keeps a screenshot of it on
  every platform. It and `MacKeyboardTests.testMenusReachTheActions` (⌘K) passed on the Mac.

**UI-test changes.** `messages.root` is now a `List`, and UIKit doesn't report a
collection view as hittable, so `UITest.showSidebar` and the relaunch test check
`messages.title` instead. `UITest.goBack` closes the detail with the navigation's Back button
(`BackButton` on iOS, the toolbar's `Back` on the Mac) and returns whether the detail
went away. `UITest.waitForText` waits for a label or value.

**The UI suite is green on iPhone, iPad and Mac.** The first Mac run found that **⌘[
does nothing in a SwiftUI `NavigationStack` on macOS 27**. The helper had sent ⌘[ to go
back, and the detail stayed open. The test now clicks the toolbar's Back button. Binding
⌘[ (and a menu command) for Mac users is noted on #16.

## For later issues

- **#8:** the sticky message and `ReadingSession.openMessageID` are in place. The
  last-read marker can live in `MessageListModel` next to `stickyMessageID`, drawn as
  a row or divider between groups. `markAllRead` already moves
  `Subscription.lastReadMessageID`.
- **#9:** the bar's font button (`messages.bar.typography`) is disabled. Enable it and
  open the text options there, as Pondscroll's `typographyControls` do. Decide whether
  the detail keeps following `ListTypography` (its `detail*` roles) or gets its own
  setting. The deferred per-topic "always render markdown" switch fits here too, with
  a V2 schema.
- **#10:** `MessageDetailView.attachmentSection` is the slot. It shows the name and
  size and fetches nothing. (Done: replaced by `AttachmentSection`. Message bodies still
  fetch no images.)
- **#16:** ⌘[ doesn't go back from the detail on the Mac. Add a Go Back command
  (⌘[) that pops `RootView.path`.
- **#17:** `MessageRow` parses markdown once per load. A 500-row list of long markdown
  bodies is the place to measure first. (Done in #104: a row reads the first 1 KB, off the main
  actor. See `65-markdown-limits.md`.)
