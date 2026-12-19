# Only ntfy's file route is a server file (#68)

The second security audit (2026-12-18, finding F-454885ee7b, high, conditional) found
that `AttachmentOrigin.of` counted **any** URL on the server's scheme, host and port as
the server's own file. A publisher could set `X-Attach` to
`https://<server>/<private-topic>/publish?message=…`. With no tap, the app's sweep and
the NSE's `PushAttachmentLoader` then sent a GET with the reader's `Authorization` to
that URL. Stock ntfy runs a publish for `GET /<topic>/publish|send|trigger`, so the
publisher could post as the reader to a topic only the reader can write to. They
couldn't read the response, but the write is the harm.

## Decision

`AttachmentOrigin.of` returns `.server` only when both of these hold:

- the URL is on the server's origin (`isSameOrigin(_:as:)`, against
  `ServerSnapshot.serverAddresses`, unchanged since #49);
- the path is exactly `/file/<one segment>` with no query, fragment or userinfo.

The segment is checked as written (no `/`, no `%`) and also rejects `.` and `..`. This
is the one place the downloader, the credential lookup and the NSE all ask, so the
three can't drift apart.

Anything else on the server's origin is `.external(host: <server host>)`. It waits for a
tap like any other link, and a tap sends no credentials. The detail view names the
host, which is accurate: it's the reader's server, but not a file the server stored.

### Why this doesn't break real attachments

- ntfy builds attachment URLs as `<base-url>/file/<id>[.<ext>]`, where the ID is the
  message's random alphanumeric ID. Neither part holds `%`, `/` or a query.
- The added address never has a path (`NtfyServerURL` rejects one), and an accepted
  `base-url` has the same origin, so there's no path prefix to allow for. A server
  behind a sub-path proxy isn't supported by ntfy either. If one turns up, its files
  will wait for a tap, the safe way to fail.
- The route is matched case-sensitively, as ntfy's router does: `/FILE/x` is external.

### Redirects

`SameOriginRedirect` used to call `AttachmentOrigin.of(...) == .server` to compare
origins. With the path check in `of`, that would have refused a same-origin redirect
from `/file/a` to anywhere else on the server. It now calls `isSameOrigin` directly, so
the redirect rule (#50) is about origins, as before. A redirect from `/file/a` to
another path on the same server is still followed, with credentials. That gives the
server no new power: it already holds those credentials and decides what its own
routes do (P5).

### Not done

- `THREAT-MODEL.md` I14 and I15 still say "origin". The code is now stricter than
  they promise. Changing an invariant's wording is Eric's call, so the exact change
  was proposed on #68 and not made here.
- The deciding fact (ntfy accepts a publish by GET and keeps a self-referencing
  `X-Attach` URL) wasn't checked against a live server. The fix doesn't depend on it.

## Tests

Named after the finding and tagged `// THREAT-MODEL I14, I15`:

- `AttachmentPolicyTests.f_454885ee7b_onlyTheFileRouteIsTheServers`: publish, send,
  trigger, the topic, `/v1/account`, the root, an empty segment, a query (including an
  empty `?`), a fragment, two segments, `..` and its encodings, `/FILE/`, a path
  prefix, `//file/` and userinfo are all external and wait for a tap.
- `AttachmentPolicyTests.f_454885ee7b_redirectsCompareOrigins`: a redirect is still
  judged by origin alone.
- `AttachmentDownloaderTests.f_454885ee7b_nonFileRouteOnServerOrigin`: the sweep
  doesn't fetch the publish URL, and a tap fetches it without credentials.
- `PushAttachmentLoaderTests.f_454885ee7b_nonFileRouteOnServerOrigin`: the NSE doesn't
  fetch it.
