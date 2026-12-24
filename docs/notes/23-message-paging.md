# Message paging (#23)

A topic used to show its newest 500 messages and nothing older, except by search
(#17's limit, `16-accessibility-and-performance.md`). Now the list pages back to the
oldest message on the device.

## How it works

- **Pages of 500.** `MessageListModel.fetchLimit` is now the page size. The model keeps a
  `pageCount`, and every load fetches `fetchLimit × pageCount` rows, newest first, plus
  one more to know whether an older page exists (`hasOlderMessages`).
- **Every reload stays on the pages loaded.** A sync write, a streamed message, an open
  or a read-state change refetches what the reader has scrolled to and no more, so its
  cost follows how far back they went, not the topic's size. A new scope, read filter,
  search or order goes back to one page, since each of those lands somewhere new.
- **Refetch rather than append.** A page is fetched as a longer prefix of the same
  query, not by offset or cursor. An offset shifts when a message arrives or is pruned
  between pages, giving duplicates or gaps, and a time cursor has to break ties among
  messages from the same second. The longer fetch costs more (see the numbers below), and
  it can't be wrong.
- **Rows are cached.** `MessageRow` parses markdown, which was 21 ms per 500 rows on the
  main actor. The model keeps the rows it built, by id, and reuses one while its snapshot
  is unchanged. A reload of four pages parses only what changed, and a new page parses
  only itself. The cache is rebuilt from each load, so it holds no more than the list.
- **What fetches a page.** A row within `olderPageMargin` (50) of the older end coming on
  screen, by the same visibility reports the last-read marker uses (on the Mac, from
  frames: `RowFrameTracker`). Not before the landing has scrolled, because oldest-first
  draws its oldest rows before it scrolls to the divider or the bottom. `didLand` and the
  end of each page check again, for a landing or a fast scroll that leaves the end on
  screen. A spinner row (`messages.olderPage`, "Loading older messages") sits at the older
  end while there's more, so a fling that outruns the fetch has something to land on.
- **Oldest-first goes in above.** The older end is the top, so a page is inserted above
  the rows on screen. The model asks the view to hold the top row on screen where it was
  (`MessageScrollTarget.keep`, scrolled to with a top anchor). That's treated like a
  landing (`awaitingScroll`), so the rows that flash past during it don't count as seen.
- **Keyboard (#16).** Space paging reaches the older end like a scroll does and fetches
  the page from there. Next and Previous (j, k and the arrows) past the last loaded row
  fetch the page first and then open the message (`adjacentNeedsOlderPage`, in the reading
  direction only: Next newest-first, Previous oldest-first).
- **Search** pages the same way. While there are more matches, the subtitle says
  `500+ matches`.

- **One page past what's on screen, no more** (#127). `loadOlder` asks for the pages shown plus one, and
  doesn't ask again by itself until that page is shown (it may be overtaken or fail). The next row to report itself does,
  so scroll-back carries on once arrivals stop.

## The last-read divider and landing (#8)

- The divider is drawn only when the list has rows on both sides of the marker. With
  more than a page of new messages, the newest page is all new, so the divider appears
  when the page holding the marker loads.
- A landing is computed from what's loaded. Oldest-first with more than a page of new
  messages, it lands at the top of the newest page, not at the oldest new message, as
  before #23. Scrolling up from there fetches the older new ones.
- A deep link (#13) to a message older than the newest page lands at the default. A
  notification is almost always for a recent message, so it doesn't load pages until it
  finds one.

## Numbers

Unit (`PondpingTests/PerformanceTests`, 10,000-message topic, 2026-12-13, the development
MacBook Air):

| Measurement | iPhone 17 simulator | Mac |
|---|---|---|
| Load an older page (500 → 1,000) | 55 ms | 61 ms |
| Reload 4 pages (2,000 rows, cached) | 63 ms | 75 ms |
| Reload both panes, one page | 27 ms | 29 ms |

The test also checks that a reload after streamed messages keeps four pages loaded, and
no more.

`mark 7,500 read` came in at 3.8 s (iPhone) and 4.3 s (Mac) against its 2.4 and 2.5 s
baselines, inside the 4× ceiling. Its code didn't change in #23, and the run before it now
fetches up to 2,000 rows several times, so it's probably a warmer machine. It's worth a
look if it grows.

UI (`PondpingUITests/PerformanceTests.testScrollingPastTheFirstPageLoadsOlderMessages`):
on the iPhone simulator, 13 flings and 48 s (3.7 s a fling, mostly the harness) to draw a
row from index 500 on. `swipeUp(velocity: .fast)` only moved about seven rows a gesture
(71 swipes, 207 s), so the test drags at 8,000 points a second and lets momentum carry it.
It matches any row past the first page rather than one id, because a fling carries a
particular row past before the query sees it.

**It's opt-in.** Fifty seconds a device for a feature few readers reach was too much to
pay on every run (Eric's call, 2026-12-13). `scripts/run-tests.sh` skips it unless
`DEEP=1` is set or `ONLY` names it:

```sh
DEEP=1 scripts/run-tests.sh ui
ONLY=PondpingUITests/PerformanceTests/testScrollingPastTheFirstPageLoadsOlderMessages scripts/run-tests.sh ui
```

Run it when the list, its loading or its paging changes. The unit tests
(`MessagePagingTests`, and the page measurements in `PondpingTests/PerformanceTests`)
always run.

## The per-topic cap (#52)

A topic keeps about its newest 10,000 messages (`10-retention.md`), so it holds at most
20 pages. Once the oldest is loaded at the cap, the older end shows a note
(`messages.topicLimit`) where the loading row was. Search now fetches in chunks of 1,000
and stops at its limit.

## Not done

- Pages aren't dropped as the reader scrolls back. 10,000 messages is 20 pages, a reload
  then refetches 10,000 rows (about 0.5 s on the store actor, off the main thread), and
  the `List` diffs 10,000 ids. Reading that far back by scrolling is unusual, and a new
  scope resets it.
