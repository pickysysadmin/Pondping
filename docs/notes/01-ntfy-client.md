# ntfy API client and models (#3)

These decisions were made on 2026-11-25 while building `Pondping/Networking/`.

## What's there

| File | Contents |
|------|----------|
| `NtfyMessage.swift` | `NtfyMessage`, `NtfyEvent`, `NtfyAction`, `NtfyAttachment`: Codable, in the server's wire format both ways |
| `NtfyServer.swift` | `NtfyServerURL` (normalisation), `NtfyTopic` (name rule), `NtfyTopicHash`, `NtfyServerConfig` (`/v1/config`), `NtfyServer` |
| `NtfyCredentialStore.swift` | `NtfyCredentials` (Basic or Bearer), `KeychainCredentialStore`, `EphemeralCredentialStore` |
| `NtfyClient.swift` | Poll, single message by ID, config, and one streaming connection |
| `NtfySubscription.swift` | A stream that reconnects with backoff and resumes without gaps |
| `NtfyError.swift` | Flat error enum with `isRetryable` |

Every networking type is `nonisolated`, because the module defaults to `MainActor` and
the Notification Service Extension (#12) and background work mustn't hop to the main
actor to parse a message.

## Decisions

**The model follows the server's source, not just the docs.** `model/message.go` has fields
and events that the subscribe API docs don't list: `sequence_id`, `poll_id`, the `copy`
action, and the `message_delete` and `message_clear` events. All of them decode. Acting on
delete and clear (removing a message, or marking it read) is up to #6.

**Decoding is forgiving.** Unknown keys are ignored. Unknown events and action kinds decode to
`.unknown(raw)`. A malformed action is dropped without failing its message, and a line that
still won't decode is skipped in both a poll and a stream. The alternative, failing the
response, would repeat on every retry, since the client resumes from the last ID it saw.
That would stall the topic for good.

**The topic hash uses the server's `base-url`, as written.** ntfy computes
`sha256("<base-url>/<topic>")` from its own config (it trims a trailing slash and forbids a
path). That's not necessarily the address the user typed, which could be a LAN IP, another
hostname, a different case, or a different port. `NtfyServer.hashBaseURL` prefers the
`base_url` reported by `GET /v1/config`, and falls back to the normalised typed URL. The
tests check the hash against the values asserted in ntfy's own
`TestServer_UpstreamBaseURL_Success`.

> **Corrected in #6.** ntfy never reports its `base-url`. `/v1/config` always sends
> `"base_url": ""` (`newConfigResponse` in the server's `server_web.go`: "Will translate
> to window.location.origin"), which `NtfyServerConfig` reads as nil. So in practice
> `hashBaseURL` is always the normalised typed URL, and pushes only route if that
> matches the server's `base-url` exactly. See `05-sync.md`.

**Normalising the base URL.** A bare host gets `https://`. The scheme and host are lowercased
and a trailing `/` is dropped. A path, query, fragment or user info is rejected. The port is
**kept as typed**, because ntfy hashes `https://host:443` and `https://host` differently.
`http` is allowed, since ntfy allows it for `base-url`.

**Credentials** are one Keychain item per server, with the account set to the normalised URL,
holding JSON (`.basic` or `.token`). Three differences from Pondscroll's store:
- an explicit access group, `8WB2PKB5YF.ca.pickysysadmin.Pondping`, so the NSE can read the item
- `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, because pushes arrive while the phone
  is locked
- `kSecUseDataProtectionKeychain` on macOS, where the file-based keychain ignores access groups

No iCloud scope.

**Streaming** uses `URLSession.bytes` with its own line splitter, capped at 1 MB a line. The
request's `timeoutInterval` (90 s, twice ntfy's default 45 s keepalive) acts as an idle
timeout, so a silent connection fails with `timedOut` without a watchdog task.

**Every other response is capped too (#48).** Polls, single messages, config, publish,
clear and delete read through `URLSession.boundedData`. See `27-response-size-limits.md`.

**Reconnecting.** `NtfySubscription` resumes with `since=<last message ID>`. Before any
message has arrived, it resumes from the `open` event's server time, so a skewed device
clock doesn't matter. The backoff doubles from 1 s up to a 60 s cap, without jitter (one
device, so no herd), and resets on each `open`. A 401 or 403, an invalid topic, or a 4xx
other than 408 or 429 ends the subscription with `.failed` instead of retrying.

**Testing the stream.** `PondpingTests/Support/StubURLProtocol.swift` (adapted from
Pondscroll) can deliver a body in chunks and then fail the load. It waits 0.1 s before
failing. Otherwise `URLSession.bytes` can throw before the consumer reads bytes already
delivered, which is a race no real socket presents. In production a drop that does lose
buffered bytes costs nothing, because the marker only advances on messages actually
received.

## For later issues

- **#4** should store `sequence_id` (updates, deletes and clears refer to it) and the server's
  reported `base_url` next to the typed one.
- **#6** adds a server by calling `config()`, then shows a warning when `hashBaseURL`
  differs from the typed address, because pushes need the server's own `base-url`. It also
  has to decide on ATS for `http://` LAN servers, and handle `message_delete` and
  `message_clear`.
- **#12**: the NSE calls `NtfyClient.message(id:topic:)` and reads credentials with
  `KeychainCredentialStore()`. Its entitlements must list the same keychain group. To map
  a push's hash back to a subscription, compute `NtfyServer.topicHash` for each.
