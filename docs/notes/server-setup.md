# Setting up a self-hosted ntfy server for Pondping push

For server admins. Pondping receives instant notifications from a self-hosted ntfy server
through the Pondping relay (#12). The relay never sees message content: ntfy sends it a
hash of the topic and a message ID, and Pondping fetches the message itself from your
server.

## The one setting

In `server.yml`:

```yaml
base-url: "https://ntfy.example.com"
upstream-base-url: "https://pondping-relay.pickysysadmin.ca"
```

Restart ntfy. Nothing else changes on the server, and Pondping needs no account or
sign-up with the relay.

## `base-url` must match what users type

ntfy hashes every topic as `sha256("<base-url>/<topic>")`, and Pondping computes the same
hash from **the address the user added the server with**. ntfy's `/v1/config` always
reports an empty `base_url`, so the app has no way to learn the real setting. If the two
strings differ in any way, the hashes differ and **pushes silently never arrive**:

| `base-url` | User typed | Push works? |
|---|---|---|
| `https://ntfy.example.com` | `https://ntfy.example.com` or `ntfy.example.com` | Yes |
| `https://ntfy.example.com` | `http://ntfy.example.com` | No (scheme) |
| `https://ntfy.example.com` | `https://ntfy.example.com:443` | No (the port is kept as typed) |
| `https://ntfy.example.com:8443` | `https://ntfy.example.com` | No (port) |
| `https://example.com/ntfy` | `https://example.com/ntfy` | No: Pondping doesn't accept a path yet |
| `https://ntfy.example.com` | `https://192.168.1.10` | No (host) |

Case and a trailing `/` don't matter: Pondping lowercases the scheme and host and drops
the slash, as ntfy does.

Tell your users the exact address to add, and make it the same as `base-url`.

## The trade-off

`upstream-base-url` takes one value. Pointing it at the Pondping relay replaces ntfy.sh as
your server's upstream, so **users of the official ntfy iOS app on your server stop
getting instant notifications**. Android isn't affected, since it doesn't use the
upstream. Opt-in forwarding to ntfy.sh as well is planned (eric/Pondping-Relay#6).

## Privacy

What the relay sees for each message: the topic hash, the message ID, the time, and your
server's IP address (used only as a rate-limit key, and never stored). Registered devices
give it their APNs token and the hashes of the topics they subscribe to.

A hash of a guessable topic on a known server can be recovered by hashing candidate
names, so **use random topic names** (for example `backups-7Qx2k9`) for anything
sensitive. See the relay's `docs/PRIVACY.md`.

## Load

ntfy sends the relay one request for **every** message on **every** topic (apart from
UnifiedPush), whether or not a Pondping user subscribes to it. A very busy server uses up
the shared relay's budget for everyone. If you publish thousands of messages an hour,
consider running your own relay (it's portable: see the relay's README) and setting its
URL in Pondping's Settings ▸ Notifications ▸ Relay.

## Checking it works

**In the app:** Settings ▸ Servers ▸ the bolt next to your server ▸ Check Instant Push
(it also opens right after you add a server). It publishes one message to a throwaway
topic, `pondping-check-<random>`, and waits for the push. "Working" means the whole chain
is right, including `base-url`. If your server denies writes by default, give the account
Pondping uses write access to those topics, or the check can't run:

```sh
ntfy access <user> 'pondping-check-*' write-only
```

**By hand:**

1. Add the server in Pondping with exactly the `base-url` address, and subscribe to a
   topic. Settings ▸ Notifications should say "On for 1 topic".
2. Lock the device and publish: `curl -d "hi" https://ntfy.example.com/<topic>`.
3. The notification should show "hi" within seconds. If it shows "New message", the push
   arrived but the message fetch failed (check that the device can reach the server). If
   nothing arrives, check `base-url` against the address you typed, and the ntfy log for
   errors from the upstream.
