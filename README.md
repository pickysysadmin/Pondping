# Pondping

An [ntfy](https://ntfy.sh) client for iPhone, iPad and Mac, built for people who run their
own ntfy server. Pondping treats notifications like an RSS feed. It has unread views, a
last-read marker, markdown, and attachments that don't expire before you get to them.

Pondping is private by design. There are no analytics and no cloud sync. Instant push goes
through [a content-blind relay](https://github.com/pickysysadmin/Pondping-Relay) that never
sees your messages.

**[Download Pondping on the App Store](https://apps.apple.com/app/pondping/id6852267016)**.
It's free, and needs version 27 or later of the operating system.

- [Website](https://pondping.pickysysadmin.ca/), with
  [support](https://pondping.pickysysadmin.ca/support/) and the
  [privacy policy](https://pondping.pickysysadmin.ca/privacy/)
- [Setting up your ntfy server](docs/notes/server-setup.md) for instant push
- [Design notes](docs/README.md): how it works, and why things are the way they are

## Building

You need Xcode with the iOS 27 and macOS 27 SDKs. Open `Pondping.xcodeproj` and run the
`Pondping` scheme. There are no third-party package dependencies.

To build for a device under your own Apple developer account, change these to your own:

- the signing team and the bundle identifiers (`ca.pickysysadmin.Pondping`, the
  notification extension's and the test targets') in the project
- the App Group and Keychain group in `Pondping.entitlements` and
  `PondpingNotificationService.entitlements`
- the same App Group in `appGroupIdentifier` (`Pondping/Persistence/Models.swift`)
- the same Keychain group in `sharedAccessGroup`
  (`Pondping/Networking/NtfyCredentialStore.swift`), with your team ID in front. If it
  doesn't match the entitlements, server sign-ins can't be saved.

A few tests check the original values, so they fail until you change them too.

**Instant push won't work in your own build with the hosted relay**, because Apple only
delivers a push that's signed for the app's own bundle identifier and team. Run
[your own relay](https://github.com/pickysysadmin/Pondping-Relay) with your APNs key, and
set its address in Pondping's Settings. Everything else works without it.

## Tests

```sh
scripts/run-tests.sh unit        # unit tests, iPhone simulator
scripts/run-tests.sh unit mac    # unit tests, macOS
scripts/run-tests.sh             # UI tests, iPhone simulator
```

The header of `scripts/run-tests.sh` lists the other options.

## Contributing, security and license

- Bug reports, ideas and pull requests are welcome. Please read
  [CONTRIBUTING.md](CONTRIBUTING.md) first, since it includes one licensing term for App
  Store distribution.
- Report security problems privately, as described in [SECURITY.md](SECURITY.md).
  [THREAT-MODEL.md](THREAT-MODEL.md) lists the risks already known and accepted.
- Pondping is free software, licensed under the GNU General Public License, version 3 or
  (at your option) any later version. See [LICENSE](LICENSE). The license doesn't cover
  the Pondping name, logo or app icons.
- [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md) credits the work Pondping borrows from.

If this app was useful, you can [buy me a coffee](https://buymeacoffee.com/pickysysadmin).
