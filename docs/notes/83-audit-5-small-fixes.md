# Seven small fixes from audit 5, and six findings that didn't hold (#127)

Written 2026-12-24. All seven findings held against the code, which eight issues had changed since the audit.

## The fixes

| Finding | What was wrong | What it does now |
|---|---|---|
| F-e080133a7b | Mark All as Read on a topic whose list hadn't loaded used the previous scope's cutoffs, and marked those messages read, on servers too | A load keeps what it read with what it was read for (`MarkAllChoice`: scope, muted rule, cutoffs, count). Without one for the scope on screen the button is off and the count line is blank. The confirmation takes the choice as it opens and marks only that, closes when the scope changes, and marks nothing for another scope |
| F-e44f590a26 | An account import renamed a topic subscribed to after its list was read | `addSubscription(topic:serverID:displayName:)` names only a row it inserts. One store call, so `subscribe`'s check-then-rename went too |
| X-e53574e9e9 | A topic once refused with 403 stayed out of the stream after a refresh cleared its warning | A refresh reopens a stream whose topics aren't the ones it would open now |
| X-588bfb5c95 | The stream's own catch-up had no server deadline | It has the 120 s one. `release` still waits for the whole pass (`79-outbox-gate.md`), and the retry starts from a different topic each time |
| F-c58bb4623e | Mark as Read on a notification waited for the whole drain | It waits 5 s. The drain carries on, and unsent clears stay queued |
| F-5f08ac5a5c | An older page overtaken by an arrival's load asked for another | `loadOlder` asks for one page more than is on screen, and doesn't ask again unless that page got there |
| X-2a73824d0e | The empty store that stands in for one that won't open was treated as real | See below |

- **What arrives while the confirmation is open stays unread.** The cutoffs used to be read at the tap, so they
  followed reloads under the dialog, and the button's count with them. Now both are fixed when it opens.
- **The reopen only follows a refresh**, the reader's or a background one, so a server that alternates 403
  and 200 costs one reopen a refresh. A 403 on the reopened stream still goes through
  `isolateForbiddenTopics`, which drops at least one topic or stops.
- **The stream's deadline bounds each catch-up, not a run of them.** After a buffer overflow the stream reconnects
  and starts another for a topic still behind, so X-588bfb5c95 can still happen in pieces under a sustained flood.
  Accepted in #139 (F-2481bb9c4f, `38-floods.md`).
- **A topic cut off by the deadline** stays in `topicsBehind`, so its marker doesn't move and its queued rows
  wait. Without the rotation in `retryCatchUp`, a topic that fills the deadline every time was polled first
  every time, and the ones after it never.

## The store that didn't open

The stand-in has no topics or messages, so anything that removes "what the store has no row for" removed
everything. With `startupFailure` set:

- attachments use a scratch folder, so neither the launch sweep nor anything else reaches the App Group's
  files. Downloads still work until the quit;
- critical-alert opt-ins aren't pruned;
- the reading session, the missed-message notices and push check results are read but not written
  (`ReadOnlySettingsStore`);
- the relay gets no `PUT`, from the front either (`81-relay-records.md` covered only background refresh). An
  old relay's `DELETE` still goes. Settings shows "Pondping couldn't open its message store, so it's leaving
  the relay registration as it was.";
- the badge and delivered notifications are left alone: a notification whose message is "missing" is taken
  away (#26).

Looked at and left: `forgetGoneMessages` (#126) only forgets this process's download failures; the alert
record isn't given to the stand-in (#119); the outboxes, prune and tombstones act inside the store. A server
added during such a launch still writes the Keychain, which is the reader's own action.

## Findings that didn't hold

Audit 5 tested these on macOS 27.3 with standalone programs. No code changed for them.

| Finding | Claim | Result |
|---|---|---|
| F-e71adccde5 | A live stream that stops reading early leaves its connection open | The server saw it close within 0.03 s, before and during the read |
| X-7040136d72 | The same for attachment downloads | The same |
| X-7943833759 | A time far in the past crashes or freezes date formatting | Returned in 5 ms. `DateFormatter` gave an empty string |
| X-5170bbb2bb | 31 nested quotes or lists freeze layout | 5 ms, using the same stacks rebuilt outside the app |
| X-5fb0249239 | A very wide 256 KB text freezes layout | 0.02 s |
| X-70173d6f8e | `ntfy.sh..` reaches ntfy.sh and counts as self-hosted | It doesn't resolve |

Apple doesn't document that the first two close, so `ConnectionCloseTests` asks a server on the loopback
interface. If it starts failing, those two findings are real again. It runs on iOS only: the Mac app's sandbox
refuses to let the test host listen, and adding `com.apple.security.network.server` for a test isn't worth it.

## Tests

`AuditFiveSmallTests`, named after the findings. Each fix was undone and its test failed. The overtaken page
needs one load to end before another, which `MessageListModel.willApplyLoad` lets the test arrange. The
badge's test stands in a closure for the real badge update, which a unit test can't watch.
