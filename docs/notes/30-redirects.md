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
`AttachmentOrigin` compares them (case, trailing dot, default ports filled in). Refusing hands
the 3xx back to the caller. It's shared by the app and the extension.

| Request | Redirect off the origin |
|---|---|
| Automatic download (app sweep, extension) | Refused, with or without credentials |
| Tapped download with credentials (own server) | Refused, so `Authorization` can't follow |
| Tapped download without credentials (usually an external link) | Followed: the reader chose the file and nothing of theirs goes with it, as a browser would |
| Confirmed `http` action | Refused |
| `NtfyClient` request or stream with credentials (#55) | Refused; without credentials, followed |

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
  `RelayClient`, which keep the default (follow; #55 later gave `NtfyClient` the rule when it carries credentials). The action passes
  `MessageDetailView.followsActionRedirect`.
- A refused action redirect shows "<label>: the server redirected to <host>, which Pondping
  didn't follow." (`MessageDetailView.actionStatus`), so the reader learns where it pointed
  without anything being sent there.

**Same-origin redirects still work** (a moved path, `/file/x` → `/file/y`), so a server
that redirects within itself, or a reverse proxy in front of it that does, is unaffected.

**Not done.** Tapped external downloads still follow redirects anywhere: the external-host
rule is about not contacting a host without a tap, and the tap is there. Following them
only within the first host would break ordinary download links (CDNs, signed URLs).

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
