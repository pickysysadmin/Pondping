# Redirects keep to the checked origin (#50)

The first security audit (2026-12-15) found that two checks made on a request's first URL
didn't survive a redirect: F-a5c5535d99 and F-3ddd8f45bc (one defect at two call sites) for
attachments, and F-c4924de193 for `http` actions.

- **Automatic downloads.** A file downloads without a tap only when it's on the server's
  own scheme, host and port (I14, `09-attachments.md`). The fetcher refused a redirect off
  that origin only when the request carried credentials, so on a server with no sign-in, or
  over `http` to a LAN server with someone on the path, a 3xx sent the device to any host,
  a LAN address included, with no tap, and stored the answer as the attachment. That's W4.
- **`http` actions.** The confirmation names one host. The action session had no redirect
  rule, so a 307 or 308 resent the publisher's method, headers and body to another host,
  which made a confirmed action a way to POST to a router or NAS on the reader's LAN.

## The rule

`SameOriginRedirect` (`Pondping/Networking/SameOriginRedirect.swift`) is the one rule: a
redirect is followed only on the first URL's scheme, host and port, compared as
`WebOrigin` compares them since #121 (case, trailing dot, default ports filled in; never when either
address has a part that can't be read, `78-web-origin.md`). Refusing hands
the 3xx back to the caller. It's shared by the app and the extension.

| Request | Redirect off the origin |
|---|---|
| Automatic download (app sweep, extension) | Refused, with or without credentials |
| Tapped download with credentials (own server) | Refused, so `Authorization` can't follow |
| Tapped download without credentials (usually an external link) | Followed: the reader chose the file and nothing of theirs goes with it, as a browser would |
| Confirmed `http` action | Refused |
| `NtfyClient` request or stream with credentials (#55) | Refused |
| `NtfyClient` request or stream without credentials (#69) | Refused, except `http` → `https` on the same host and port |
| Relay registration `PUT` / `DELETE` (#69) | Refused |
| Any other `boundedData` caller that passes no rule (#69) | Refused |

**Where it's applied.**

- `AttachmentFetching.fetch` takes `followsRedirectsOffOrigin`. `AttachmentDownloader`
  passes `isUserInitiated && credentials == nil`, and `PushAttachmentLoader` passes `false`.
  Credentials win over the flag inside `AttachmentFetcher.redirectPolicy`, so a caller can't
  send them off the server by asking for redirects. A refusal is
  `AttachmentFetchError.redirectRefused`, whose message now says "with your sign-in or
  without a tap". Like any other automatic failure, later sweeps skip it
  (`failedAutomatically`), and a tap is still offered.
- `URLSession.boundedData` gained `followsRedirect`. Its `BoundedBodyReader` is the task's
  delegate, so the rule has to live there: a session-level delegate on `actionSession` would
  be shadowed, and `boundedData` would need a session-wide rule for `NtfyClient` and
  `RelayClient`, which kept the default (follow; #55 later gave `NtfyClient` the rule when
  it carries credentials, and #69 gave it to both for every request). The action passes
  `MessageDetailView.followsActionRedirect`.
- A refused action redirect shows "<label>: the server redirected to <host>, which Pondping
  didn't follow." (`MessageDetailView.actionStatus`), so the reader learns where it pointed
  without anything being sent there.

**Same-origin redirects still work** (a moved path, `/file/x` → `/file/y`), so a server
that redirects within itself, or a reverse proxy in front of it that does, is unaffected.

**Not done.** Tapped external downloads still follow redirects anywhere: the external-host
rule is about not contacting a host without a tap, and the tap is there. Following them
only within the first host would break ordinary download links (CDNs, signed URLs).

## Requests without credentials (#69)

The second security audit (2026-12-18) found two paths still following redirects
anywhere, because nothing of the reader's went with them:

- **F-6232a3b47f, `NtfyClient` without credentials.** Polls, the stream, `/v1/config` and
  the extension's poll-by-ID followed any 3xx, so a server (P5, or P4 on an `http` LAN
  server) could make the app and the NSE send repeated GETs to any host and path, a LAN
  host it can't reach itself included, with no tap. The other host's answer was filed as
  the server's. For the NSE that's W5: it fetched from a host other than the stored server
  (I8).
- **X-2a4bfee8b0, relay registration.** `RelayClient.send` passed no rule, so a 307 or 308
  from the relay (P3) resent the automatic `PUT` or `DELETE /v1/registrations`, with its
  JSON body, to any host and path, a LAN one included.

Carrying no credentials only means nothing leaks. The redirect still makes the device
contact a host nobody chose, with no tap, which is the same defect #50 fixed for
attachments.

**The rule now.** Every `NtfyClient` request and stream, and every relay request, follows
a redirect only on its own origin. `NtfyClient` without credentials also follows one move
off it: `http` to `https` on the same host and port
(`SameOriginRedirect.allows(_:from:upgradingToHTTPS:)`, and
`SameOriginRedirectPolicy(allowsHTTPSUpgrade:)` for the stream). That's the case the old
"follow anywhere" was kept for, an `http` address whose server upgrades it, and it reaches
only the host the reader added. The ports match when they're equal (`http://h:8080` →
`https://h:8080`) or both are their scheme's default (`http://h` → `https://h`). A downgrade,
another port or another host is refused. With credentials even the upgrade is refused: the
system would drop `Authorization` on it (#55), and the 401 that followed would read as a
wrong password rather than a redirect. The reader can add the `https` address instead.

**`boundedData`'s default** was `{ _ in true }`, which is how the relay came to follow
anywhere without anyone choosing it. It's now nil, meaning the request's own origin, so a
caller has to ask for more. `NtfyClient` and the `http` action pass their own rule, and
`RelayClient` passes `SameOriginRedirect.allows` explicitly.

A refused redirect hands the 3xx back. In `NtfyClient` it's a non-retryable `httpFailure`,
and at the relay it's `RelayError.rejected`, which is shown and not retried; a relay has no
reason to redirect its registrations off its own origin.

Regression tests: `HostileServerTests` `f_6232a3b47f_redirectRefusedWithoutCredentials`
(poll, poll-by-ID, config and stream, tagged I8), `f_6232a3b47f_httpsUpgrade` (followed on
the same host, refused with credentials, and the rule's edges), and
`x_2a4bfee8b0_relayRedirectRefused` and `x_2a4bfee8b0_boundedReadDefault`.

## Testing redirects with the stub

`StubExchange.redirect(to:status:)` answers through `URLProtocolClient`'s
`wasRedirectedTo`, so the session's redirect delegate is asked as on the network. After a
refusal the session waits for the protocol to deliver the 3xx as the response; without
that the task timed out after 60 s. So the stub always delivers it and finishes. A session
that followed has moved to a new load and ignores those calls. Tests that refuse check
`StubURLProtocol.requests` holds only the first URL, which is what fails if a redirect is
followed.

Regression tests: `AttachmentFetcherTests` (`f_a5c5535d99_*`, the tap and credential
cases), `AttachmentDownloaderTests` and `PushAttachmentLoaderTests` (`f_3ddd8f45bc_*`, the
flag each caller passes), `MessageTextTests` and `NtfyClientTests` (`f_c4924de193_*`, the
action's rule, the status text, and `boundedData` refusing and following on the stub).
