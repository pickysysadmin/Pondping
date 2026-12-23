# Polls are stored as they arrive (#114, step 1)

Written 2026-12-22. #114 gives each server a lane of its own. This is its first step, which stands
alone: a poll no longer sits in memory whole, so several servers can be polled at once. The lanes
came after it (`72-server-lanes.md`).

## What changed

A poll was read to the end (up to 16 MB), decoded, then stored. Now `NtfyClient.poll` hands over
batches while the rest is still arriving, and sync stores each before the next is decoded.

- **A batch** is 500 messages, or ends at the one that passes 512 KB on the wire. By count alone, 1 MB
  lines would make a batch as big as the poll.
- **The download pauses** once 256 KB waits for the consumer (`BoundedChunkReader`). It uses a data task's
  delegate and `suspend()`, not `AsyncBytes`, which costs about 12 µs a byte in Debug.
- **The limits are the same:** 16 MB, 20,000 lines, 60 s, 1 MB a line. A cut poll says so (#100), and
  decoding stays off the main actor (#105).
- **`X-Messages-Truncated` is judged on the first batch**, which has the oldest message kept (#109).

## What behaves differently

- **A poll that fails or is cancelled part way keeps the batches already stored**, and the next poll
  carries on from there. Before, it was all thrown away. That's safe for the marker because ntfy sends
  oldest first, and the topic still counts as behind (`61-sync-marker.md`).
- **The 60 s deadline now includes the time spent storing.** A slow device may need another poll for
  a long backlog.
- **Unsubscribing during a poll ends the download** at the next batch, since the store refuses it.

## Peak memory

Above idle, on a Mac, Debug build, a file store and servers on the same Mac. Each case ran in its own process
after the change. Before it, the three ran one after another in one process.

| Servers at once | Poll each | Before | After |
|---|---|---|---|
| 1 | 5,000 messages of 4 KB | 47 MB, 2.5 s | 29 MB, 0.8 s |
| 5 | 5,000 messages of 4 KB | 169 MB, 5.9 s | 52 MB, 4.1 s |
| 5 | 24,000 messages of 800 bytes | 249 MB, 20.6 s | 71 MB, 18.6 s |

Single runs, so read them as rough: the one-server case gave 20 MB in another. Not measured on an iPhone.

## For the lanes

- **Allow about 15 MB for each poll running at once**, and limit how many do.
- **A paused download still times out.** The request's 30 s idle timeout keeps running while the task is
  suspended (measured with a 2 s timeout and a 6 s pause). So a wait for a slot in the middle of a
  poll has to be short. Lanes hold one only to decode and store, never while waiting for a server.
- **After a pause, up to about 3 MB more arrived**, from a server on the same Mac. It counts towards the
  16 MB.
- **`Data(chunks.joined())` copies a byte at a time in Debug.** It made five polls take 13 s instead of 0.8.

## Tests

`HostileServerTests.pollDeliversBeforeItEnds`, `chunksPause`; `BoundedWorkTests.pollBatches`,
`pollChunkBoundaries`; `SyncMarkerTests.partialPollIsKept`. All but `pollChunkBoundaries` were run with what
they check undone, and failed. I6g in the threat model gained the batches and the pause.
