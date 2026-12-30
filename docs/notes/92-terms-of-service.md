# A server that wants its terms accepted (#145)

Written 2026-12-30. ntfy 2.41 lets an admin set `terms-url`, `terms-last-updated` and
`terms-accept-deadline`. After the deadline, an account that hasn't accepted gets a 403 for every
topic, and Pondping said "Access refused. Check its access on the server", which sends the reader to
look at the wrong thing.

## How ntfy says it

Checked in 2.41.0's source and against the server itself:

- The answer is a 403 with `"code":40303`. 40301 is the ordinary refusal and 40302 is something else.
  Older versions don't use 40303.
- It's checked for each request to a topic: poll, stream, publish, clear and delete. `/v1/account`
  still answers 200, so Test Connection passes. That's right: the address and the sign-in are fine.
- An open stream isn't cut off at the deadline. The reconnect is refused.
- Accepting is done in the server's web app (or `POST /v1/account/terms`).

## What Pondping does

- **`SyncProblem.termsNotAccepted`**, "Terms not accepted", wherever "Access refused" would have been:
  the sidebar, subscribing, adding from a link, importing, and the push check.
- **It says where to accept, and links nowhere.** The answer carries a `link` and a sentence, both
  chosen by the server. A tappable address there could lead to a page that asks for a password (#54), so neither is
  read. Pondping doesn't accept terms for the reader either.
- **Explained once, under the server's name** (`SubscriptionSidebarView.notedProblem`), where server
  problems go. A topic's row has only a triangle, so on an iPhone nothing would have said what to do.
- **Flagged on each topic**, like a refusal: a refresh asks again, and an accepted server recovers.
- **Queued read clears and server deletes wait.** An ordinary 403 drops them, because read-only
  credentials won't change by themselves. This one is a step the reader is about to take, and dropping
  the queue would leave other devices unread for good. So the topic's outbox stays closed, and a clear
  refused this way is kept like a 429.

## Reading a refusal's body

Until now a refused response failed on its headers. A 403's code is in its body, so
`NtfyClient.check` throws `RefusedResponse`, and the bounded readers then read up to 4 KiB of that
body, under the request's own deadline, before failing. The stream has no deadline, so it gets the
request one for this. Anything that isn't ntfy's JSON, is cut off, or never ends is an ordinary 403,
as before. Only the integer is compared.
