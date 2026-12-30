# App Store listing: Pondping 1.0

Copy for App Store Connect, field by field (#18). `scripts/check-listing.py` checks the
lengths against Apple's limits. The reasons behind the choices are in
`docs/notes/90-app-store-submission.md`.

| Field | Value |
|---|---|
| Bundle ID | `ca.pickysysadmin.Pondping` |
| App Store link | <https://apps.apple.com/app/pondping/id6852267016> (Apple ID `6852267016`). No country code, so it works everywhere |
| Platforms | iOS (iPhone and iPad) and macOS, one app record |
| Primary category | Utilities (matches `LSApplicationCategoryType`) |
| Secondary category | Developer Tools, or none |
| Copyright | 2026 Eric Schewe |
| Privacy Policy URL | `https://pondping.pickysysadmin.ca/privacy/` (exactly this, slash included) |
| Support URL | `https://pondping.pickysysadmin.ca/support/` |
| Marketing URL | `https://pondping.pickysysadmin.ca/` |
| Price | Free |
| Content rights | Contains third-party content, with the necessary rights. As with Pondscroll: it ships none and shows only what the reader's own server sends |

## Name (30)

```none
Pondping
```

## Subtitle (30)

```none
A reader for your ntfy server
```

## Promotional text (170)

```none
Read the notifications from your own ntfy server like a feed: unread counts, a marker where you left off, and instant push through a relay that never sees your messages.
```

## Keywords (100)

```none
self-hosted,homelab,notifications,push,alerts,monitoring,markdown,topics,pubsub,unread,messages
```

The name and subtitle are already indexed, so "ntfy", "reader" and "server" are left out.

## What's New, 1.0.1 (4000)

```none
• Long Markdown messages that arrive as a text file now open formatted, instead of showing their raw text.
• Search now covers tags as well as titles and messages. You can search for a tag's emoji too.
• A small icon marks a message's tags.
• If your ntfy server needs you to accept its terms of service, Pondping now says so, instead of "Access refused".
```

## Description (4000)

```none
Pondping is an ntfy client for people who run their own server. It treats notifications like a feed you catch up on, not a stream of banners that are gone once you've swiped them away.

READ, DON'T SWIPE
• Unread counts for every topic, and one Unread view across all of them
• A marker that shows where you stopped reading
• Markdown, tags, priorities and action buttons
• Separate font and text size choices for the message list and the message
• Search the messages you have
• Light and dark themes

INSTANT PUSH THAT NEVER SEES YOUR MESSAGES
Add one line to your ntfy server's configuration and messages arrive within seconds. Your server tells Pondping's relay only that something arrived, and Pondping fetches the message straight from your server. The relay never receives the title, the text, the attachments, the topic's name or your sign-in.

ATTACHMENTS THAT DON'T EXPIRE
An ntfy server deletes attached files after a while. Pondping downloads the files on your own server and keeps them on your device, up to a size you choose. Files linked from other websites are only downloaded when you tap.

YOUR TOPICS, YOUR RULES
• Sign in with a username and password, an access token, or nothing at all
• Subscribe by name, from a link, or by importing the topics saved to your ntfy account
• Mute a topic, rename it, or choose how long its messages are kept
• Optional inboxes that gather the unread messages of one priority from every topic
• Read status that syncs through your ntfy server, so your other devices keep up

AT HOME ON THE MAC
A native Mac app with keyboard shortcuts, a menu bar item and the option to open at login.

PRIVATE BY DESIGN
No accounts with us, no analytics, no ads, no tracking and no cloud sync. Your messages stay on your device. The relay keeps your device's push token and a fingerprint of each topic you follow, so it knows which device to wake, and the privacy policy lists exactly what it sees and for how long.

WHAT YOU NEED
An ntfy server, ideally your own. Instant push needs a change to the server's configuration. Topics on ntfy.sh work too, but without instant push: they update while the app is open and when it refreshes in the background.

Pondping is free and open source. If you enjoy it, you can leave an optional tip in Settings. Tips unlock nothing.

Pondping is an independent app. It isn't made or endorsed by the ntfy project.

AI DISCLOSURE
Pondping's code was written with Claude Code, an AI coding tool. The app was designed, reviewed and tested by its developer on a real iPhone, iPad and Mac.
```

**Never describe Pondping as a medical, life-safety or alarm product**, here or in the
review notes (`docs/notes/13-critical-alerts.md`, rule 8). 1.0 has no critical alerts, so
nothing here mentions them.

## Screenshots

In `screenshots/`, taken by `scripts/store-screenshots.sh`. Upload in file-name order, from
the `light` or the `dark` folder. App Store Connect scales the sizes down for smaller devices.

| Slot | Folder | Size |
|---|---|---|
| iPhone 6.9" | `screenshots/iphone/` | 1320×2868 |
| iPad 13" | `screenshots/ipad/` | 2752×2064 |
| Mac | `screenshots/mac/` | 2880×1800 |

## What's New

Not shown for a 1.0. From 1.0.1 on, write it here first.

---

## App Privacy ("nutrition label")

**Yes, we collect data from this app**, and then two types. Eric's decision, 2026-12-25.

| Data type | In App Store Connect | Purpose | Linked to the user? | Tracking? |
|---|---|---|---|---|
| The APNs push token | Identifiers > Device ID | App Functionality | No | No |
| Topic fingerprints (hashes) | Other Data > Other Data Types | App Functionality | No | No |

Both are in `Pondping/Resources/PrivacyInfo.xcprivacy` too. Nothing else is declared: the
relay doesn't store IP addresses, and Apple handles tips.

## Age rating

Answer **No** or **None** to everything. The messages come from the reader's own server.
Pondping supplies no content, and has no address bar, public posting, chat or advertising.

## Accessibility labels

| | iPhone and iPad | Mac |
|---|---|---|
| VoiceOver | Yes, checked by ear on 2026-11-30 | Not until Eric has listened to it, menus included |
| Larger Text | Yes | No, the Mac has no Dynamic Type |
| Dark Interface | Yes | Yes |

## Availability

Everywhere except **China mainland**, as with Pondscroll: Apple requires an ICP filing
there, which an individual developer outside China can't get.

## In-app purchases

Five **consumables**. **An ID is permanent, so check each one twice before saving.**

| Product ID | Reference and display name | Description | US price |
|---|---|---|---|
| `pondping.tip.small` | Small Tip | A small thank-you to the developer. | $0.99 |
| `pondping.tip.medium` | Medium Tip | A medium thank-you to the developer. | $4.99 |
| `pondping.tip.large` | Large Tip | A large thank-you to the developer. | $9.99 |
| `pondping.tip.generous` | Generous Tip | A generous thank-you to the developer. | $19.99 |
| `pondping.tip.humongous` | Humongous Tip | A humongous thank-you to the developer. | $99.99 |

- **Review screenshot:** the Support Pondping screen. One picture does for all five.
- **Review notes, for each:** `Settings > Support Pondping offers optional consumable tips. They unlock nothing, and every feature works without them.`
- **Select all five on the version page** before submitting. The first in-app purchases have
  to go in with a build. The iOS and Mac versions share them.

---

## App Review information

**Sign-in required:** yes. The user name and password are `PONDPING_REVIEW_USER` and
`PONDPING_REVIEW_PASSWORD` in `.env`. The server's address isn't committed either:
`docs/DEV_INSTANCE.md` (gitignored) has these notes with it filled in.

**Run `scripts/seed-review-server.sh` just before submitting.** The server deletes messages
after three days, and the script leaves enough for about six.

```none
Pondping is a client for ntfy, an open source notification server that people host themselves. It has no service of its own, so a server is needed to use it. We have set one up for review, with sample topics.

To sign in:
1. Tap "Add Your Server" on the welcome screen.
2. Server address: <SERVER>
3. Under Sign-in, choose "Username & Password" and enter the user name and password given above.
4. Tap Add. Pondping then offers to import the topics saved to the account: home, servers, backups and pond-camera. Subscribe to all four. Their messages download in a few seconds.

Things to try:
- Open "Unread" to see the unread messages from every topic, or open one topic.
- Open "Nightly backup finished" in backups for a formatted message, and "Movement at the pond" in pond-camera for an attachment.
- The gear at the top of the sidebar opens Settings. On the Mac, choose Pondping > Settings.

To see a push notification: allow notifications when asked, open https://<SERVER> in a browser, sign in with the same user name and password, and publish a message to the topic "home".

Push notifications carry only the messages that the user's own server sends to topics the user subscribed to. They are never used for marketing.

In-app purchases: Settings > Support Pondping offers optional consumable tips. They unlock nothing, and every feature works without them.
```
