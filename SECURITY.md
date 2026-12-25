# Security Policy

## Scope

This repository is a personal hobby project maintained by one person in their spare time.
It is provided as-is under the GPL, without warranty. That said, I take security reports
seriously and will do my best to address genuine vulnerabilities promptly.

This policy covers the Pondping app for iPhone, iPad and Mac: this source code and the
builds published on the App Store. Problems in the push relay go to
[Pondping Relay](https://github.com/pickysysadmin/Pondping-Relay/blob/main/SECURITY.md).

## Reporting a Vulnerability

Please contact me privately so I have a chance to investigate and release a fix before
the issue is disclosed publicly. Please don't open a public issue for a security problem.

**GitHub:** use [Report a vulnerability](https://github.com/pickysysadmin/Pondping/security/advisories/new)
on the repository's Security tab. Only you and I can see the report, and we can discuss
it and agree on a fix there.

**Email:** `eric@pickysysadmin.ca`, if you'd rather not use GitHub.

I use [Proton Mail](https://proton.me), so if you also have a Proton Mail account,
your message will be end-to-end encrypted automatically. Otherwise, you can use my
PGP public key below to encrypt your report before sending if you'd like.

### PGP Public Key

Fingerprint: `7e939b9d996f2c55011f054d9e5623939b09aa50`

```
-----BEGIN PGP PUBLIC KEY BLOCK-----

xjMEZkkOiRYJKwYBBAHaRw8BAQdAU5FcJKQyiXiPxa8ha56xJYaxGFYKIJ7E
vhf9ZWFSgzrNLWVyaWNAcGlja3lzeXNhZG1pbi5jYSA8ZXJpY0BwaWNreXN5
c2FkbWluLmNhPsKMBBAWCgA+BYJmSQ6JBAsJBwgJkJ5WI5ObCapQAxUICgQW
AAIBAhkBApsDAh4BFiEEfpObnZlvLFUBHwVNnlYjk5sJqlAAACA3AP9rx5Ke
Dpj9FTB5iObHDJJwb+fcz4as7sdgZnSwfkrvzQEAp7a+mit1ieGOVcK8lsiE
K5BPBo37Quv6w7m4ChttjwbOOARmSQ6JEgorBgEEAZdVAQUBAQdAufcj3pDQ
AYZb+CxM5QxbHO142tcrV8fzyJ1fSphpKlIDAQgHwngEGBYKACoFgmZJDokJ
kJ5WI5ObCapQApsMFiEEfpObnZlvLFUBHwVNnlYjk5sJqlAAAKeVAPoCf5Bl
qSjqWWfflwT3odGatLAiNXPwdiBqSKccP/fjdQEAhoOe+sepRobB7JCQEY++
f0GoJfcdCrqX6j5xVw6QOAE=
=/oT/
-----END PGP PUBLIC KEY BLOCK-----
```

Please include in your report:
- A description of the vulnerability and its potential impact
- Steps to reproduce or a proof-of-concept (if possible)
- The app version and build, and the device and OS version you saw it on
- Your ntfy server version, if a server is involved
- Any suggested mitigations you have in mind

I will acknowledge your report within **7 days**, though as a solo developer
with a day job, a faster reply is not always possible. I'll keep you updated as I work
through the issue.

## What to Expect

- I'll confirm whether I can reproduce the issue and consider it a valid vulnerability.
- I'll work on a fix in a private branch and release it as soon as I reasonably can.
  App Store releases also have to pass App Review, which can add a few days.
- I'm happy to credit you in the release notes / changelog if you'd like — just let me
  know your preferred name or handle.
- I follow a **90-day disclosure timeline**: if a fix isn't ready within 90 days, I'll
  let you know and we can agree on next steps together.

## Out of Scope

Given the nature of this project, the following are generally not considered
in-scope vulnerabilities:

- Issues that require physical access to an unlocked device, or a jailbroken device
- Vulnerabilities in the [ntfy](https://github.com/binwiederhier/ntfy) server or Apple's
  frameworks, which are best reported upstream. Pondping bundles no third-party packages
- Theoretical vulnerabilities with no practical attack vector
- Issues in older, unsupported versions (check the latest release / `main` branch)

## Supported Versions

I only maintain the latest version. If you're running an older version,
please update before reporting.

## Public Disclosure

I follow a coordinated disclosure approach. Once a fix is released, I'm happy for you to
publish your own write-up. Please give me at least 30 days after the fix is
out before doing so.

---

## Known Limitations / Accepted Risks

The following are known security trade-offs that have been evaluated and accepted for this
project. [THREAT-MODEL.md](THREAT-MODEL.md) lists them all, with the reasoning for each.

- **A guessable topic name can be recovered from its hash:** for instant push, the relay
  receives `sha256(<server address>/<topic>)`, never the name. Someone who holds the hash
  and knows the server can still find a guessable name by hashing candidates. Use random
  topic names for anything sensitive.

- **The relay, Cloudflare and Apple see metadata:** they see topic hashes, message IDs,
  timing, device tokens and IP addresses, never message content. The relay's
  [privacy document](https://github.com/pickysysadmin/Pondping-Relay/blob/main/docs/PRIVACY.md)
  describes exactly what it sees and stores.

- **A made-up push can show a generic notification:** someone who knows a topic's hash can
  make the relay send a push for a message that doesn't exist. On an unmuted topic it
  shows and sounds a "New message" alert with no content from the sender. Pondping only
  shows message text it fetched from your own server.

- **Your ntfy server sees everything:** ntfy has no end-to-end encryption, so the server
  can read your messages. Pondping treats its responses as untrusted input, and never
  sends one server's credentials to another.

- **Plain HTTP works on the local network:** you can add an `http://` server at a private
  address or a local name. Anyone on that network path can then read your messages and
  your sign-in. iOS and macOS refuse plain HTTP to public hosts. For HTTPS, the system's
  trust store decides, with no certificate pinning.

- **Tapping what a publisher sent can contact other hosts:** opening a link, downloading an
  attachment from another site or confirming an HTTP action tells that host your IP
  address. Pondping never does any of these by itself.

- **An HTTP action can do something other than its confirmation says:** the confirmation
  shows the method and destination, and says nothing about the publisher's headers and
  body. Pondping refuses the well-known headers that override the method, path or host,
  but a server that takes them from a less common header, the body or the query can still
  act differently. Your ntfy credentials are never sent with an action.

- **Messages and attachments are readable after the first unlock:** they're encrypted until
  the device is unlocked for the first time after a restart, and readable by the system
  after that, because the notification extension has to save messages while the device is
  locked. Credentials are in the Keychain and never leave the device, not even in a backup
  restored to another one.

---

*This policy was last updated: 2026-12-25*
