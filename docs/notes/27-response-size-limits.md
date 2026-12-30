# Response size limits (#48)

The first security audit (2026-12-15, at `274c33e`) found that every response Pondping
read whole into memory had no size cap, and that a tapped download had no cap and no total
timeout. Only the live stream had a limit (1 MiB a line). A hostile or broken server, a
publisher's `http` action URL, or someone on the path to an `http` LAN server could send
hundreds of megabytes. The request timeout counts idle time only, so a steady trickle
never times out either.

## One bounded read

`URLSession.boundedData(for:limit:overflow:checkResponse:)` in
`Networking/BoundedRead.swift` reads a body up to `limit` bytes. Past the limit it either
throws `URLError(.dataLengthExceedsMaximum)` (`.fail`) or returns the first `limit` bytes
marked truncated (`.truncate`). Stopping early cancels the task, so the rest is never
downloaded. A declared `Content-Length` over the limit is refused before reading under
`.fail`. `checkResponse` runs on the headers, so a refused status throws as itself and its
error page is never read. A 403 from an ntfy server is the one exception (#145): its first 4 KiB are
read for ntfy's error code, under the same deadline (`RefusedResponse`, `92-terms-of-service.md`).

Every request that keeps a body in memory goes through it: `NtfyClient` (through one
private `read`), `RelayClient` and the `http` action. The stream and `AttachmentFetcher`
don't keep the body, and count their own bytes as before. The extension compiles
`BoundedRead.swift` too (a membership exception in the project).

**A data task with a task-specific delegate, not `bytes(for:)`.** The first version
iterated `URLSession.AsyncBytes`, which hands the body over a byte at a time. In a Debug
build that cost about 12 µs a byte: the 16 MiB poll test took over three minutes. The
delegate's `didReceive data:` gets whole chunks, and the same test takes about half a
second. (A run in between still took minutes: it was linking a stale build of the
`AsyncBytes` version. If a timing looks wrong, touch the file and rebuild before
believing it.) A unit test checks it on
`URLSession.shared` with a `data:` URL, since the stub tests use their own session.

## The limits

| Response | Limit | Over it |
|---|---|---|
| Poll (`poll=1&since=`) | 16 MiB | truncated to its last complete line |
| Single message (`poll=1&id=`, the extension) | 256 KiB since #105 (`messageBodyLimit`, `66-bounded-work.md`) | `NtfyError.malformedResponse` |
| `/v1/config`, publish | 1 MiB, the same as a stream line | `NtfyError.malformedResponse` |
| Clear, delete, `/v1/account` (status only) | 64 KiB | the rest dropped unread |
| Relay registration (only the error code is read) | 64 KiB | truncated; it fails to decode and the status decides |
| A 403 from an ntfy server (only the error code is read, #145) | 4 KiB | the rest dropped unread; without a code it's an ordinary 403 |
| `http` action (status only) | 64 KiB, and a 60 s resource timeout | the rest dropped unread |

ntfy's message limit is 4 KB by default (`message-size-limit`), and a longer body becomes
an attachment, so one message line is a few KB. 1 MiB leaves a generous server plenty of
room. A poll gets 16 MiB: ntfy caches 12 hours by default, and even a busy topic's backlog
is well under that.

**A poll past its limit isn't an error.** Failing it would fail every retry too, and stop
the topic syncing for good, the same reasoning as skipping undecodable lines (#3). The
server sends oldest first, so the complete lines are a prefix of the backlog. The `since=`
marker moves to the last one kept, and since #100 the same catch-up carries on from there, for
up to four polls (`61-sync-marker.md`). Later ones (foreground, pull to refresh, background
refresh) do the rest. The cut-off line is dropped, never decoded. A
poll that's one endless line yields nothing, so that server's topic gets no messages, and
the other servers still sync.

**Not done:** a total deadline on ntfy requests. The trickle no longer costs memory, only
time, and catch-up polls servers one after another, so a server that trickles slowly
delays the servers after it until its 30 s idle timeout. The extension's session already
has a 20 s resource timeout.

## Downloads (F-e6931625cc)

- **`AttachmentPolicy.hardCeiling` is 1 GB.** No download writes more, a tap or No Limit
  included. No Limit now means "the reader's limit is lifted", not "no limit at all", and
  a file that declares more than 1 GB is skipped even under No Limit. ntfy's default file
  limit is 15 MB.
- **A tap is capped near the declared size:** the size plus 10%, at least 1 MB
  (`tapLimit(declaredSize:)`), or the ceiling when no size is given. A file that says it's
  20 KB and streams forever stops at 1.02 MB. A tapped file that runs over says "It's
  larger than the message said, or over Pondping's 1 GB limit." instead of blaming the
  reader's limit.
- **`AttachmentDecision.download` always carries a `maxBytes`** (no longer optional).
  `AttachmentFetching.fetch` still takes an optional, for its own tests.
- **`AttachmentFetcher.sharedSession` has a 30-minute resource timeout**, enough for
  1 GB at about 5 Mbit/s. Before, it had only the 60 s idle timeout and the default
  seven-day total. The extension passes its own session (15 s / 20 s).

## Tests

Named after the findings: `f_fece639150_*` and `x_539e099878_*` in `NtfyClientTests`
(a poll past its cap, one endless line, a single message, a declared `Content-Length`,
config, a huge 404 page, clear/delete/account bodies, publish), `f_8d2fa7f753_actionBounds`
in `MessageTextTests`, and `f_e6931625cc_*` in `AttachmentPolicyTests` and
`AttachmentDownloaderTests`. `boundedRead` and `boundedReadSharedSession` test the helper.
