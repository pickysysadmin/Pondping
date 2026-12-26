# The sidebar's focused selection

Written 2026-12-25 (#143). On the iPad and the Mac the selected sidebar row is drawn on blue while the sidebar has
focus, and on grey otherwise. The rows' text and icons used fixed `Palette` colours, so the unread count was 1.2:1 to
1.6:1 on the blue.

## White text wasn't enough

The system's own blue is too light for white text at 4.5:1, measured from the store screenshots:

| | Fill | White on it |
|---|---|---|
| iPad, light | 0, 129, 246 | 3.8:1 |
| iPad, dark | 24, 169, 255 | 2.6:1 |
| Mac, light | 0, 112, 245 | 4.5:1 |
| Mac, dark | 0, 122, 255 | 4.0:1 |

So the fill changed too, to `Palette.focusedSelection`:

- **iPad:** a darker blue, set with the list's `.tint`. White on it is 5.4:1 in both appearances.
- **Mac:** `NSColor.selectedContentBackgroundColor`, the darker shade of the reader's accent colour that AppKit puts
  under a selected row's text. The Mac ignores a tint there, so `focusedSelectionBackground()` draws it over the
  system's fill, in the same shape. With the default accent, white is 5.4:1 in light and 6.3:1 in dark.

## How the text follows it

`SidebarRowStyle` wraps a row's palette colour. It reads `backgroundProminence`, which the list sets to `.increased`
inside the focused selected row only, so the grey selection keeps the palette's colours. **A new icon or text in
`SubscriptionSidebarView.row` needs it too.**

It picks white where white reaches 4.5:1, and black elsewhere. That matters on a Mac with an orange, yellow or green
accent (or pink, in light mode): white on yellow is 2.1:1. One of the two always reaches 4.5:1.

## Things to know

- **The list's tint reaches everything in it.** The server headers' "…" buttons set the system blue back, because the
  darker blue is hard to see on the dark sidebar. The empty sidebar's buttons take the darker blue, which their white
  labels gain from.
- **The accessibility audit doesn't guard this.** It passed with the bug, because contrast under the iPad's glass
  sidebar is exempt (`16-accessibility-and-performance.md`).
- `PondpingUITests/SidebarSelectionTests` measures the title, icons and count on the iPad, in light and dark, on
  Unread, Urgent, High and a topic that's muted with its own retention. It skips on iPhone.
  It runs on the Mac too since #18, where a row's screenshot leaves the monogram out and "!!" needs a wider gap to count
  as one piece.
- `PondpingTests/SidebarSelectionTests` draws the real sidebar on the Mac with its row focused, and needs nobody at the
  machine. It also checks the text on any fill.
- **The grey selection is unchanged**, as #143 asked. The count on it is a little under 4.5:1: 4.2:1 and 3.8:1 on the
  iPad (light, dark), 4.1:1 and 3.4:1 on the Mac.
- Pondscroll's sidebar has the same problem: eric/Pondscroll#129.
