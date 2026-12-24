# Notifications end to end on an iPad (#131)

Written 2026-12-24. An iPad Air (5th generation) on iPadOS 27.3.1, a Release build, a real ntfy
server and the real relay. The memory figures are in `17-extension-memory.md`.

## Found and fixed

- **A tapped notification didn't replace an open message** (`12-routing-onboarding.md`).
- **A GIF of many tiny frames took the extension to 39.8 MB** (`17-extension-memory.md`).

## Works as designed

- **App in front, in the background and not running.** Priorities 1 and 2 show no banner, 3 shows
  one, 4 and 5 are Time Sensitive.
- **Sounds, listened to by Eric.** Priorities 3, 4 and 5 sounded. The first try was silent because
  the iPad's alert volume was down, which is separate from the media volume.
- **Locked.** A normal and an urgent message both sounded and showed their text, and the normal one,
  sent first, woke the screen. Tapping the urgent one opened it.
- **Silent Mode** showed the banners with no sound.
- **Do Not Disturb** with Time Sensitive notifications off, and no apps allowed, held back a normal and
  an urgent message. With Time Sensitive notifications on, the urgent one showed and sounded.
- **Taps** from a cold start, from the background, from Unread, and between two topics.
- **Buttons.** Mark as Read lowers the badge, and a `view` button opens its page.
- **Mute.** A muted topic is silent and out of the badge. With messages arriving as it was muted,
  only those sent before the tap made banners.
- **Updates, clears and deletes.** An update replaces the notification. ntfy sends no push for a
  clear or a delete, so those notifications stay until the app next runs.
- **Replays.** A repeated push is silent and downloads nothing. A made-up ID gives the generic text.
- **Badge.** It matched the unread count each time.
- **Servers.** One that takes 45 seconds, or answers 500, gives the generic text; the slow one after
  about 20 seconds.
- **Unsubscribing with the relay down (#125).** The push shows only the generic text, and the owed
  removal goes out at the next launch or return to the front. **With the app ended, iOS also launched
  it in the background after 30 minutes, and the removal went out then.**
- **Read clears with the app suspended (#123).** Mark as Read waited for the app's return, and a
  message updated in the meantime stayed unread, with no clear sent.
- **Storage nearly full (#126).** With the total lowered to 12 MB, six 3.5 MB photos in the same
  second left three kept, and the other three arrived without their file. iOS ran the pushes one
  after another, so the reservations between overlapping pushes never came into play. The app's
  sweep kept to the limit too.
- **Updating from the build before #125.** Pushes went on arriving before and after the first launch,
  and the old saved values became one record holding both topics. An owed removal saved by the old
  build wasn't part of this; unit tests cover it.

## Not covered

- Critical alerts, which need the entitlement (#15).
- An iPhone.

## For the next device test

- Taps through XCUITest are sometimes dropped on the iPad, so repeat and check each one.
- `devicectl` can only copy from the App Group's `Library`, not `Attachments`.
- A store made by hand needs real values in every column: a missing `ZTAGS` crashed the extension,
  which the app's own rows never do.
