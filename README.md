# Pondping

An [ntfy](https://ntfy.sh) client for iPhone, iPad and Mac, built for people who run their
own ntfy server. Pondping treats notifications like an RSS feed. It has unread views, a
last-read marker, markdown, and attachments that don't expire before you get to them.

Pondping is private by design. There are no analytics and no cloud sync. Instant push goes
through a content-blind relay that never sees your messages.

## Building

You need Xcode with the iOS 27 and macOS 27 SDKs. Open `Pondping.xcodeproj` and run the
`Pondping` scheme. There are no third-party package dependencies.

To build for a device under your own Apple developer account, change the signing team,
the bundle identifiers (`ca.pickysysadmin.Pondping` and its test targets) and the App Group
and Keychain group in `Pondping.entitlements` to your own.

## Tests

```sh
scripts/run-tests.sh unit        # unit tests, iPhone simulator
scripts/run-tests.sh unit mac    # unit tests, macOS
scripts/run-tests.sh             # UI tests, iPhone simulator
```

The header of `scripts/run-tests.sh` lists the other options.

## Contributing and license

- Bug reports, ideas and patches are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md)
  first, since it includes one licensing term for App Store distribution.
- Pondping is free software, licensed under the GNU General Public License, version 3 or
  (at your option) any later version. See [LICENSE](LICENSE). The license doesn't cover
  the Pondping name, logo or app icons.
