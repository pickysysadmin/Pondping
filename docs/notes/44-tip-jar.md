# Tip jar (#65)

A **Support Pondping** screen with five consumable tips, copied from Pondscroll. The design,
the StoreKit traps and the reasoning are in Pondscroll's
`docs/notes/04-tipJar.md` (`~/Documents/Gitrepos/Pondscroll`), and they all hold here.
**Read that note before changing anything in `Pondping/Features/Support/`.** This note
records only where Pondping differs, and the checklist for switching it on.

## What's the same

- `TipProduct`, `TipStore` (behind `TipStoring`, with the update sequence and the finish
  call injected for tests) and `SupportView` are Pondscroll's, with the names changed.
- The button stays hidden until `Product.products(for:)` returns something (Pondscroll
  §6). There's no compile-time flag, so the feature ships invisible and appears on its own
  once the products are approved.
- `Transaction.updates` is listened to from launch, every verified transaction is finished,
  an unverified one is neither finished nor thanked for, and a refund is finished without
  a thank-you.
- There's no restore button and no nagging. The words are "Tip" or "Support", never
  "Donate". Prices come only from `displayPrice`. The thank-you lives in memory only.
- `AppEnvironment.tips` is `FakeTipStore` for UI tests **and the unit-test host**. The
  fake sells nothing unless a UI test passes `-PondpingUITestTipOffers`.
- The `.storekit` file is `PondpingTests/Pondping.storekit`, never under `Pondping/`, since
  the synchronized group would copy it into the app. The scheme's Run StoreKit
  Configuration is `../../PondpingTests/Pondping.storekit`. Pondscroll found that prefix by
  trial (`../` and `container:` load nothing, silently).

## Pondping's deltas

| | Pondscroll | Pondping |
|---|---|---|
| Product IDs | `pondscroll.tip.*` | `pondping.tip.small`, `.medium`, `.large`, `.generous`, `.humongous` |
| Button | After Send Feedback | Just before Acknowledgements. About's planned order is Version, Build, Built, (Last Push Memory, #24), Send Feedback (#76), Support Pondping, Website (#77), Privacy Policy (#78), Acknowledgements |
| Copy | "Pondscroll is free…" | "Pondping is free and always will be. If it's useful to you, a tip helps cover the yearly fee Apple charges to keep it on the store. Nothing in the app is locked behind it." |
| `.storekit` in tests | `Bundle(for: BundleMarker.self)` | `Fixture.bundle`, the anchor the other fixtures already use |
| "Test host gets the fake" | `AppEnvironment()` | `AppEnvironment(location: .inMemory, defaults: <own suite>)`, because a default environment wipes the host's scratch defaults suite |
| Sheet | — | `.preferredColorScheme(settings.theme.colorScheme)`, like every Pondping sheet |
| "Absent" UI test | Checks the button isn't drawn next to Acknowledgements | Scrolls to Acknowledgements, then asks `scrollTo` for the button, which scrolls past the end and back before giving up (#76–#78 add rows after it later) |

The tiers, row labels, prices, the `.storekit` file's contents (apart from IDs) and every
test case in `TipStoreTests` are Pondscroll's.

## Privacy

Eric approved on #65 (2026-12-18) the one new thing that leaves the device: when Settings
appears, StoreKit asks the App Store for the five product IDs. A purchase goes to Apple
through StoreKit's own sheet. StoreKit 2 verifies transactions on the device, so there's
no receipt server and nothing in `Networking/`, and nothing goes to the relay or any other
server of ours.

- **`check-network-rules.sh`** doesn't flag StoreKit: it isn't `URLSession`, so no
  `// network-rule:` marker was needed. The one `Data(contentsOf:)` is in `TipStoreTests`,
  reading the bundled `.storekit` file, and the check doesn't scan tests.
- **App Store privacy label: tips add nothing to it.** (The label itself is no longer "Data
  Not Collected", because of what the relay stores: `90-app-store-submission.md`, #18.) Apple's
  "collect" means sent off the device where the developer or a partner can read it.
  Purchases are handled by Apple, and the developer sees only App Store Connect's
  aggregate sales, as with Pondscroll, whose label is the same.
- **`THREAT-MODEL.md`** names the App Store in System and as principal P9 (see the commit).
- **`ACKNOWLEDGEMENTS`**: nothing to add, since there's no third-party code.
- The About footer, "collects no analytics and keeps your messages on this device", is
  still true.

## Tests

- `TipStoreTests` (unit, serial, `SKTestSession`): the IDs pinned, the `.storekit` file
  selling exactly the ladder as consumables, ladder order, unknown IDs empty, retry after
  a thrown load, success and repeat, failure, cancel (both ways), failed verification, a
  tip never loaded, Ask to Buy approval through the listener, the listener discarding an
  unverified one, the test host getting the fake, and the fake empty by default.
  Pondscroll §8 lists what `SKTestSession` can't do and why `init` takes the updates and
  the finish.
- `TipJarTests` (UI, against the fake only): no button by default; with the launch
  argument the button opens the screen, a row reaches the thank-you, and Done returns to
  Settings.
- **Not automated, so checked by hand:** the real purchase sheet from Xcode with the
  StoreKit configuration, on iPhone and on the Mac, and `Transaction.updates` through
  Xcode's Transaction Manager. Then the sandbox, after the products exist.

  **Checked by hand on 2026-12-19** (Eric, run from Xcode with the scheme's StoreKit
  configuration): on the iPhone simulator and on the Mac, the button appeared, the
  screen listed the five tips, the purchase sheet came up, a tip reached the thank-you,
  and a second tip went through too. Both transactions showed as finished in the
  Transaction Manager. That also proves the scheme's `../../PondpingTests/` path loads.
  Still to do: the sandbox purchase on a device (checklist step 5).

**Results:** unit tests pass, 652/652 on iPhone and 655/655 on the Mac. The iPhone UI
suite passes (53 passed, 7 skipped: the live-server and Mac-only tests), and
`TipJarTests` passes again after the button moved. A Release build has no `.storekit` file:
it lives only inside `PondpingTests.xctest`.

## Switch-on checklist

The Paid Applications Agreement and the Small Business Program are already done on this
account, so this starts at the products.

1. **Create the five consumables** in App Store Connect, with exactly these IDs, checked
   twice before each is saved (an ID is permanent once approved):
   `pondping.tip.small`, `pondping.tip.medium`, `pondping.tip.large`,
   `pondping.tip.generous`, `pondping.tip.humongous`. Price points as Pondscroll's
   ($0.99, $4.99, $9.99, $19.99, $99.99 US); display names Small Tip, Medium Tip, Large
   Tip, Generous Tip, Humongous Tip. The display name and description are user-visible.
2. **A review screenshot per product** of the Support Pondping screen, plus review notes:
   "Settings > Support Pondping offers optional consumable tips. They unlock nothing,
   and every feature works without them." (This line also goes in #18's review notes.)
3. **Submit them with the v1 binary (#18).** The first IAP submission has to go with a
   build.
4. **Delete nothing.** `Pondping.storekit` and the scheme setting stay: the setting only
   affects running from Xcode, never an archive.
5. **A sandbox purchase on a real device** before release. A local `.storekit` run never
   touches Apple's purchase system, so a wrong product ID first shows up there.
