# Sessions that keep nothing (#97)

Five findings of audit 4, about what a `URLSession` remembers between requests.

## Decisions

- **Every session comes from `URLSession.keepingNothing(_:)`**
  (`Networking/PrivateSession.swift`): no cookies, no cache, no credential
  storage. The callers pass a configuration with their own timeouts. Before,
  each session turned the stores off for itself. The ntfy client used
  `URLSession.shared` and turned off nothing (F-3a7ab79f71, F-b96467eca3), and
  the action and attachment sessions left the credential storage on
  (X-604617b4d7, X-62311c82eb).
- **`scripts/check-network-rules.sh` fails on a session made any other way**, so
  a new one can't miss a store.
- **The shared cache and cookie store are cleared at every launch**
  (`SharedSessionLeftovers`), because earlier builds left credentials there. No
  flag: Pondping no longer uses either, so it costs almost nothing.
- **The extension invalidates its session after each push** (X-372dd809ee). The
  audit was unsure it mattered, and so is the measurement below, but it's one
  line. Not a static session: the process is suspended between pushes, and a
  connection kept from the last one may be dead.
- **`user:password@` in an action's or attachment's URL still works.** It answers
  that request's challenge and isn't kept for the next.

## Measured (macOS 27.3, a local server, made-up credentials)

- A default session wrote the response body and `Authorization: Bearer …` to
  `Cache.db-wal`, with no caching header from the server.
  `removeAllCachedResponses()` in a later process removed both from the files.
- An ephemeral session that had fetched `http://alice:pw@host/…` answered a later
  401 for `http://host/…` with the same sign-in. With `urlCredentialStorage = nil`
  the later request stayed a 401, and the first still worked.
- 300 ephemeral sessions grew memory by about 49 KB each when dropped and 32 KB
  each when invalidated, in one run. That's too rough to call a leak.
- `URLCache` can still answer from memory after `removeAllCachedResponses()` on the
  same instance, though the disk is empty. The purge test uses one instance per
  "launch" for that reason.

## Threat model

Eric approved these (2026-12-22): I15, I19 and I27 now promise no credential storage
as well as no cookies or cache, and I23 says the same of the ntfy client's session.

## Tests

`PrivateSessionTests`, `x_604617b4d7_actionSessionKeepsNoCredentials`,
`x_62311c82eb_attachmentSessionKeepsNoCredentials`, and the network-rules check for
the extension's invalidation, which no unit test can reach.
