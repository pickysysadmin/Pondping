# Mark All as Read from the sidebar (#62)

Marking a topic, a server or an inbox read without opening it first. Before
this, the only way was Pane 2's bar button (and ⌘K on the Mac), which asks
first.

## Where it is

| Row | Menu | Identifier | Marks |
|-----|------|------------|-------|
| Topic | Its context menu (touch-and-hold, right-click), and the Mac's **Topic** menu | `sidebar.markRead` | That topic, muted or not |
| Server | The header's ••• menu on iOS and iPadOS, its right-click menu on the Mac | `sidebar.serverMarkRead` | Every topic on the server, **muted ones included** |
| Unread | Its context menu (new; it had none) | `sidebar.inboxMarkRead.all` | Every topic, muted included, as Unread lists them |
| Priority inbox | Its context menu (new) | `sidebar.inboxMarkRead.<urgent\|high\|…>` | That priority, leaving muted topics out unless **Include Muted Topics** is on, as the inbox lists them (#41) |

- **"Mark All as Read" with no ellipsis**, since nothing follows, and the
  bar's `checkmark.circle` icon so the two read as one action.
- **No confirmation** (Eric, 2026-12-18). A touch-and-hold or right-click is
  already deliberate. Pane 2's button keeps its confirmation.
- **Disabled, not hidden, with nothing unread**, as the bar's button is, so
  the menu doesn't change shape between rows.
- **Not a swipe action.** A swipe is too easy to trigger with no confirmation.
- **No shortcut in the Mac's Topic menu.** ⌘K is the list's, and it asks
  first. A key combination is easy to press by mistake, so a shortcut here
  would make the version with no confirmation the easier one to reach.
- **A server includes its muted topics.** They're still listed under its
  header, so "this server" means every topic the reader sees there.

## One path for both entry points

`AllReadMarker` (`Features/Messages/AllReadMarker.swift`, owned by
`AppEnvironment`) is the only way in. (Since #94 the Home Screen
icon's menu uses it too: `55-icon-quick-action.md`.) Pane 2's button calls
`markOpenListRead(_:)` (since #127 with the `MarkAllChoice` its confirmation took as it opened,
`83-audit-5-small-fixes.md`), and the sidebar calls `markAllRead(_:)` with a
`MarkAllReadTarget` (`.scope` for a topic or inbox, `.server`). Both end the
same way:

1. `MessageListModel.didMarkAllRead(coveringScope:)` reloads the open list.
   When what was marked covers the list's scope (the same scope, or a server
   whose topic is open), it also drops the sticky message and takes away the
   divider, as the bar's mark always did. A mark somewhere else only reloads
   the rows and counts. A sticky message in Unread from a topic just marked
   stays, as a sticky message stays after any read.
2. `SidebarModel.load()`. Its `totalUnread` changing is what `RootView`
   watches for the badge (`refreshBadge()`, which also removes the delivered
   notifications of read messages, #26), the menu bar extra (#21) and read
   sync's clears (#28). So the sidebar's mark gets all of them with no
   extra calls.

The last-read marker (#8) moves in the store, as for the bar's mark: each
affected topic's marker goes to its newest message at or before the cutoff.
In a priority inbox it goes only as far as that priority's newest (#41).

## The cutoff

The bar's mark uses the newest message the list had *loaded*, since that's
what the reader saw. The sidebar has no list open on the scope, so the cutoff
is the scope's newest message **in the store at the moment of the tap**, read
with the scope's own muted rule. A message that lands between that read and
the write stays unread.

Since #83 there's a cutoff **for each topic** (`ReadCutoffs`), not one for the
scope or the server: one server's future `time` made a single cutoff reach
past other servers' unseen messages. See `50-mark-all-read-bounds.md`.

## The server in the store

`MessageScope` has no server case (`.all`, `.subscription`, `.priority`).
Adding one would reach every `switch` over it, the list's queries and the
reading session's restore, for one menu item. Instead the store had
`markAllRead(inSubscriptions:through:)`, which marked a set of topics in one
save. Since #83 there's one store method, `markAllRead(through:)`, taking a
cutoff for each topic: a server's mark is its topics' cutoffs merged, so the
server, a topic and an inbox can't differ in what they queue for read sync or
where the marker lands. It saves page by page (`50-mark-all-read-bounds.md`);
the counts and the badge still move once, after the sidebar's reload.

## Tests

- `PondpingTests/SidebarMarkAllReadTests.swift`: a topic (muted, from its own
  row), a server (muted included, the other server untouched, markers), the
  store's server cutoff (per topic since #83), Unread, a priority inbox with and without muted
  topics, the open list covered and not, and Pane 2's path reloading the
  sidebar.
- `PondpingUITests/SidebarMarkAllReadTests.swift`: touch-and-hold a topic and
  the server's ••• menu (right-click on the Mac). The row's count goes, and
  no alert or action sheet comes up.
