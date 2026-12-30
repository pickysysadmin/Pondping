# Submitting to the App Store (#18)

Written 2026-12-25. **1.0 build 1 was submitted for iOS and macOS that day**, built from `0c6c695`, with the
five tips. The listing, the review notes and the answers for App Store Connect are in
`docs/appstore/listing.md`.

**1.0 was approved and went on sale on 2026-12-27**:
<https://apps.apple.com/app/pondping/id6852267016>. Link to it without a country code (`/ca/`),
so it isn't tied to one country's store. From here on, a security fix waits off `main` until
its release is available (`CLAUDE.md`, "GitHub mirror").

**1.0.1 build 2 was uploaded for iOS and macOS on 2026-12-30**, built from `01452eb` (#145, #146,
#147 and the tag icon). Eric submits it.

On that day the public listing offered the Mac only the iPad app ("Designed for iPad. Not
verified for macOS"), and Apple's lookup API didn't list `MacDesktop` as it does for
Pondscroll. Check the macOS version's status in App Store Connect before saying it's out.

## The privacy label declares what the relay stores

**Decision (Eric, 2026-12-25):** Device ID (the APNs push token) and Other Data Types (the
topic hashes), both for App Functionality, not linked to the user and not for tracking.

Apple counts data as collected when it leaves the device and the developer can access it "for a
period longer than what is necessary to service the transmitted request in real time". The relay
keeps both for up to 60 days, so "Data Not Collected" would contradict our own privacy policy.
The exceptions for optional disclosure don't fit, because registering isn't something the reader
submits each time.

- **Not linked:** the relay has no accounts, names or stored IP addresses to tie them to.
- **Not declared:** IP addresses (used in memory, never stored), the app version (ignored) and
  tips (`44-tip-jar.md`).
- The app's `PrivacyInfo.xcprivacy` says the same. The extension sends the relay nothing, so its
  manifest declares no collected data.
- **If the relay starts storing anything else**, the label, the manifest and the website's policy
  all change with it.

## Both manifests were missing two required-reason APIs

They declared only UserDefaults. The code also uses these, in files the extension compiles too:

| Category | Used for | Reason |
|---|---|---|
| File timestamps (`contentModificationDateKey`) | The attachment sweeps leave recent files alone (#82, #101) | `C617.1`, files in the app's or the App Group's container |
| Disk space (`volumeAvailableCapacityForOpportunisticUsageKey`) | No automatic downloads when the disk is nearly full (#71) | `E174.1`, enough room to write files |

App Store Connect refuses builds over this, and nothing before an upload says so.
`scripts/check-decisions.sh` now fails when the app or the extension uses one of these APIs
without declaring it.

## 1.0 ships without critical alerts

Apple hadn't answered the request by 2026-12-25. `CRITICAL_ALERTS` stays off, so nothing shows in
the app, and the listing doesn't mention them. #15 stays open for an update.

## The reviewer's account

A normal user on the dev instance, with four sample topics saved to its account, so Import from
Account offers them right after sign-in. It can't read any other topic. The server's address and
the sign-in stay out of the repo (`docs/DEV_INSTANCE.md` and `.env`, both gitignored).

The server deletes messages after three days, and a review can start later than that.
`scripts/seed-review-server.sh` publishes now and also schedules messages up to three days ahead,
which covers about six. **Run it just before each submission**, and again if a review drags on.

## Archiving and uploading

As Pondscroll did it, from the terminal, for `iOS` and then `macOS`:

```sh
A=~/Library/Developer/Xcode/Archives/$(date +%F)/Pondping-iOS-1.0-1.xcarchive
xcodebuild archive -scheme Pondping -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$A" -allowProvisioningUpdates
xcodebuild -exportArchive -archivePath "$A" -exportOptionsPlist ExportOptions.plist \
  -exportPath <folder> -allowProvisioningUpdates
```

`ExportOptions.plist` has `method` `app-store-connect`, `destination` `upload`, `teamID`
`8WB2PKB5YF`, `signingStyle` `automatic` and `uploadSymbols` true. With `destination` `export`
it writes the signed app instead, to check before anything is sent.

- An uploaded build number is used up, even if the build is rejected. Raise
  `CURRENT_PROJECT_VERSION` in all four targets for the next one.
- Check the exported app's entitlements: the APNs environment has to be `production`.
