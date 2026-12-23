# An http action does what its confirmation says (#95)

Audit 4 found two ways a publisher could make the confirmation for an `http`
action misleading. Both are now closed in `NtfyAction.httpRequest()`, which
builds the request the confirmation describes.

Since #115 that sentence is the dialog's title, with the label below it, so a label can't push the host
out of view (`73-foreign-names.md`).

## The method (F-4a2b291ca2, F-a90e260fd4)

The confirmation reads "Sends a *METHOD* request to *host*.", and `URLRequest`
accepts any string as a method. A method of `GET request to safe.example. Sends
a` put a fake host in front of the real one.

Only GET, HEAD, POST, PUT, PATCH, DELETE and OPTIONS are accepted now, in any
case, with POST still the default. **An action with any other method gets no
button**, as an action with a non-web URL already did.

- A list, not HTTP's own token rule: `SAFE.EXAMPLE` is a valid token.
- Not replaced by POST: that would send something the publisher didn't ask for.

## The Host header (F-60ee4def90)

A publisher's `Host` header could reach a different site on the confirmed
server. It's dropped, whatever its case, and the publisher's other headers are
still sent as is.

## Tests

`MessageTextTests`: `f_4a2b291ca2_unknownMethodsAreRefused`,
`knownMethodsAreSent` and `f_60ee4def90_hostHeaderIsDropped`, tagged I19.
