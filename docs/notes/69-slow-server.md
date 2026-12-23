# Saying a server is slow (#111)

Written 2026-12-22. A server's row in Settings says "Slow to respond: last catch-up took 48 sec"
when it was.

- **In Settings, not the sidebar.** It's for whoever runs the server. The sidebar shows what a reader
  needs to act on: unreachable or reconnecting.
- **Slow is over 10 s**, `ServerTime.isSlow` with the full deadline, the limit that also set the visiting
  order until #114.
- **Measured in `SyncEngine.slowCatchUps`**, apart from the marks `ServerTime` kept until #114. A mark could
  come from a background refresh or an attachment and stay for weeks (`64-server-time.md`).
- **What counts:** a refresh the reader asked for, and the catch-up when a stream connects, if it
  covers every topic. The latest one replaces the time, or removes it if it was quick.
- **What doesn't:** a background refresh, including one the reader joins while that server is being
  polled; a cancelled catch-up; a subscribe's, which polls only the new topics.
- **A failed catch-up counts by its time too.** A failed poll doesn't change a live server's state in
  the sidebar, so one that kept running out of time would show nothing at all.
- **Not saved.** The next launch catches up and measures again.
- **The words give the time and don't blame the server.** The reader's connection, or a large first
  sync, can be the reason. VoiceOver reads the units in full.

## Tests

`SlowCatchUpTests` (unit), and `SettingsTests.testSlowServerSaysSo` with the fixture's
`-PondpingUITestFixtureSlow`.
