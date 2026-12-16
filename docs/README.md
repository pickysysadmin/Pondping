# Pondping design and planning docs

These are project documents. They ship with the source but never with the app.

Nothing here is referenced by `Pondping.xcodeproj`. The Xcode project uses file-system
synchronized groups, which add anything inside `Pondping/` to the app target, so design
documents live here at the repo root instead.

The roadmap and its decisions live in the tracking issue, eric/Pondping#20. The original
outline is eric/Pondping#1.

## Layout

| Path | Contents |
|------|----------|
| `docs/notes/` | Architecture, decisions, and feature notes, with one file per topic |
| `docs/logos/` | The app icon generator (#30): pixel-art goose drawn in Python + Pillow, its rules, variants and a preview sheet. Change the code and regenerate; never hand-edit the icon PNG |

### `docs/notes/`

| File | Contents |
|------|----------|
| `00-architecture.md` | **Start here.** Principles, stack, identifiers, code layout, data flow, the push relay design, and the project setup decisions |
| `01-ntfy-client.md` | The ntfy API client (#3): message model, URL normalisation, the topic hash, credentials, streaming and reconnects, and what #4, #6 and #12 inherit |
| `02-persistence.md` | SwiftData persistence (#4): models, the App Group store, the `since=` marker, upsert, mark-all-read, prune, the UI-test fixture, and what #5, #6, #8, #10, #11 and #12 inherit |
| `03-app-shell.md` | App shell (#5): split view, sidebar sections, sort and hide-read, empty states, the reading session, Settings on each platform, UI-test helpers, and what #6, #7 and #9 inherit |
| `04-gentle-test-runs.md` | `GENTLE=1` test runs: why there's no hard CPU cap on macOS, how the simulator watcher works, and the benchmark results |
| `05-sync.md` | Servers, subscriptions and sync (#6): the sync engine, one stream per server, catch-up order, deletes, clears and updates, error classes, the add-server and subscribe flows, ATS, and what #7, #10, #12 and #13 inherit |
| `06-messages.md` | Message list, detail and markdown (#7): the block-tree markdown renderer and its trade-offs, no image fetching, rows and emoji tags, search, sticky and mark-all (and where its confirmation is anchored, #35), the detail path and restore, action buttons (http asks first), Apprise-escaped bare URLs and aligned columns (#31), and what #8, #9, #10 and #17 inherit |
| `07-last-read.md` | Last-read marker (#8): `lastReadAt` as the marker's server time, forward-only advancing, what counts as seen, visits and the frozen divider, landing, the deep link for #13, message order, why the scroll test swipes to the top (#44), and what #9, #11, #13, #16 and #17 inherit |
| `08-typography-settings.md` | Typography and appearance settings (#9): `AppSettings` replacing the sidebar and message preferences, separate list and body type, Dynamic Type, the "AA" popovers, theme, Mark Read When Opened, Render Markdown, the Settings sections and Acknowledgements, and what #10, #11, #12, #13, #16 and #17 inherit |
| `09-attachments.md` | Attachments that don't expire (#10): own-server files download and external links wait for a tap, the policy and size cap, Wi-Fi only as request flags, the on-disk layout and path safety, backup exclusion and file protection, one queue, races, removal and the orphan sweep, the detail's states, and what #11, #12, #16 and #17 inherit |
| `10-retention.md` | Retention and auto-prune (#11): Never as the default and as "never delete", overrides without a schema change, Keep Unread, attachments pruned early and not fetched back, when pruning runs (launch, foreground, Settings closing, `BGProcessingTask`, the Mac's scheduler), the Storage, Retention and Usage sections, the 10,000-message per-topic cap (#52), and what #12, #13, #16 and #17 inherit |
| `11-push.md` | Push (#12): the extension target and its shared files (membership exceptions, the pbxproj round trip), entitlements and APNs environments, registration that follows the store, muted topics left unregistered, the extension's steps, timeouts and content, priority levels, the badge, images, the Darwin signal, the relay URL setting, what #13 and #15 inherit, and the Mute / Unmute items that #40 added |
| `12-routing-onboarding.md` | Notification routing, background refresh and onboarding (#13): the router and cold-start taps, Mark as Read and view-action buttons, per-label categories, `BGAppRefreshTask` and the relay keep-fresh, the welcome and the moved permission prompt, Instant Push setup, the push health check, what #16 and #17 inherit, #25's cold-launch tap fixes, and #26's clearing of read messages' notifications (dismissing doesn't mark read), `NotificationTapTests` and `RoutingLog` |
| `13-critical-alerts.md` | Critical alerts (#15). **The rules promised to Apple in the entitlement request**, then what the request said, the `CRITICAL_ALERTS` build flag, the opt-in in the App Group defaults, the lenient `apple` object, the gate, the toggle, why muting keeps the opt-in (#40), and how to switch it on once Apple grants the entitlement |
| `14-macos.md` | macOS polish (#16): the menu bar and its shortcuts, focused actions, j/k/Space in the views and not the menu, Next and Previous, one `Window` and why, staying open with no window, the launch-argument bug behind #9's missing windows, the Mac's seen tracking, minimum widths, the badge after reading, banners, and the backlog |
| `15-links.md` | Topic links and Paste (#14): the `ntfy://` format as the Android app reads it, pasted `https://` links, what's refused, where a link goes, confirming before anything is contacted, the topic check in Add Server, `PasteButton` and why, the URL type, and what's left to check by hand |
| `16-accessibility-and-performance.md` | Accessibility and performance (#17): the accessibility audit as a test at default size and AX5, what it found and fixed (contrast, text-style fonts, hit areas, the iPad sidebar at AX5), every exemption and its evidence, the Mac audit with every check on and VoiceOver in the Mac's message list (#22: rows as buttons, dates as rows, link actions), driving VoiceOver from a script, what still needs VoiceOver by hand, the 10,000-message baselines, coalesced reloads for streaming, and the extension's memory log |
| `17-extension-memory.md` | The Notification Service Extension's memory (#24): measuring it without a debugger (the App Group report, Settings → About, `devicectl`), the APNs environment taken from the provisioning profile, the numbers on an iPhone (4–6 MB), why store size doesn't matter, when to revisit, and the inbox design that wasn't built |
| `18-mac-extension-startup.md` | The Mac's extension never started (#27): the "sluggish startup" kill on every push, the idle process and the unanswered `apple-extension-service` connection, the missing `NSExtensionService_Subsystem` and the Mac-only Info.plist that adds it, why duplicate app copies didn't matter (but which copy usernoted picks), and how to check it in the log |
| `20-background-attachments.md` | Attachments that arrive while the app is closed (#33): why a pushed `.txt` said Expired (the extension fetched images only, and background refresh never swept), the extension now keeping every type under 5 MB, background refresh awaiting a cancellable sweep, the trade-off against a background `URLSession`, and what to check on a device |
| `21-mac-login-and-menu-bar.md` | Open at login and the menu bar extra (#21): `SMAppService.mainApp` as the source of truth, a login launch told apart by its Apple Event and hidden with no window, the launch work moved out of `RootView` so a windowless launch still prunes, schedules and registers, the menu bar extra's own model and its muted rule, how it was checked with a fake login event, and what Eric still checks on a real login |
| `19-read-sync.md` | Read sync across devices (#28): ntfy's clear call and what the server does with it (write access, cached, not forwarded to the relay), the outbox in schema V2, what queues a clear and what doesn't, the sender's response handling and backoff, the setting, the web UI's one-way limit, the privacy note, and how an unread outlasts a replayed clear (#34) |
| `22-mac-ui-suite.md` | The Mac UI suite as a whole (#36): `XCUIApplication.open(_:)` starting a second app instance that stole the front for the rest of the run, the fix through `NSWorkspace` aimed at the running instance, the Window menu that had no way back to the window (SwiftUI lists no `Window` scene on macOS 27; now a Pondping item, ⌘0), the test query that hid it by matching Recent Items, the `bringToFront` guard, the false leads, and how to spot a stray instance |
| `23-message-paging.md` | Scrolling back past a topic's newest 500 messages (#23): pages as a longer prefix of the same query, reloads kept to the pages loaded, the row cache, what fetches a page, oldest-first holding its place, the keyboard across a page, the divider, numbers |
| `24-priority-inboxes.md` | Priority inboxes under Unread (#41): five toggles and no master switch, ntfy's names (no "Critical"), the muted-topics decision (an Include Muted Topics toggle, off by default; Unread unchanged), the store's scope and counts, mark all read's marker, falling back to Unread, the `[priority]` index and why not `[priority, isRead]`, one predicate per kind of scope, baselines |
| `25-delete-messages.md` | Deleting a single message (#42): local by default and Sync Deletes with Server off by default, undo instead of a confirmation (the 10 s window, what waits for it, restoring whole rows), shake to undo and why the system's didn't fire, ⌫ and the Mac's menu, why the `since=` marker was already safe and the push hole tombstones close, their expiry, the server delete route and the generic `OutboxSender`, schema V3 |
| `26-network-numbers.md` | Numbers from a server or the relay that crashed the app (#46): the `open` event's time near `Int64.max` and the clamped `wholeUnixSeconds`, a NaN or huge negative `Retry-After` checked in `RelayClient` and again where it becomes a `Duration`, why an `open` time far from the device clock isn't rejected, and the sweep of the other network numbers |
| `27-response-size-limits.md` | Response size limits (#48): one bounded read (`URLSession.boundedData`) for every body kept in memory, why a data-task delegate and not `AsyncBytes`, the limits per response, a poll cut at its last complete line instead of failing, the 1 GB download ceiling, tapped downloads capped near their declared size, and the 30-minute download timeout |
| `28-markdown-backtracking.md` | Markdown bodies that backtracked (#47): the bare-URL regex was quadratic in a word's length, replaced by the linear `BareURL` scan that finds the same matches (checked against the old regex on random text), why no input cap, and timings showing the parser and `NSDataDetector` are linear |
| `29-reported-base-url.md` | The server-reported `base_url` (#49): accepted only with the same scheme, host and port as the added address, because it decided credentials, automatic downloads and the push hash; checked where it's read as well as stored; what the add-server sheet says; why no `http`→`https` upgrade; existing relay registrations unchanged |
| `30-redirects.md` | Redirects that escaped the host rules (#50): one same-origin rule (`SameOriginRedirect`) for automatic downloads, downloads with credentials and confirmed `http` actions; only a tapped download without credentials follows a redirect anywhere; the rule in `boundedData`'s task delegate; the refused-redirect status; testing redirects with the stub |
| `31-ats-local-networking.md` | What `NSAllowsLocalNetworking` lets through (#51): checked on OS 27, plain `http` reaches private, link-local and loopback addresses, bare names and `.local`, but ATS refuses public IP literals (the audit's finding didn't hold), so no app-level check; `AppTransportSecurityTests` pins it; CGNAT (Tailscale's 100.64/10) is refused too |
| `server-setup.md` | For ntfy server admins: `upstream-base-url`, why `base-url` must match the address users type, the trade-off with the official iOS app, privacy, load, and checking it works |

## Conventions

- Use Markdown for everything textual. Reference images with relative paths, such as `![](../screenshots/foo.png)`.
- Number notes files in the order they were written: `01-<topic>.md`.
- When a session makes a decision or departs from one in #20, record it in `docs/notes/`
  and add the file to the table above.
- `docs/DEV_INSTANCE.md` (test server details) is gitignored. Never commit it.
