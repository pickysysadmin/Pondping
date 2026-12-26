#!/bin/zsh
#
# Fails when a settled decision that no unit test can reach has been undone
# (#108, #113, docs/notes/70-unpinned-decisions.md): what's in the entitlements
# and plists, which code may call what, and the order of the extension's steps.
#
# It's a grep, not a parser, on purpose, like check-network-rules.sh and
# check-threat-model.sh: no dependencies, well under a second, and
# `scripts/run-tests.sh` calls it before every unit run.
#
# A failure is a finding. Read the note it names before changing the check: if
# the decision itself changed, Eric agreed to that first, and the note and this
# script change with it.
#
set -u
cd "$(dirname "$0")/.."

APP=Pondping
NSE=PondpingNotificationService
PROJECT=Pondping.xcodeproj/project.xcproj
failures=0
fail() { print -u2 "$1"; failures=$((failures + 1)); }

# The lines of $1 from the first match of $2 to the next match of $3.
section() { awk -v from="$2" -v to="$3" '!on && $0 ~ from { on = 1; print; next } on { print; if ($0 ~ to) exit }' "$1"; }
# Swift source matching $1 under the app and the extension, without comments.
code() { grep -rnE --include='*.swift' "$1" "$APP" "$NSE" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//'; }
# Stdin without its comment lines.
uncommented() { grep -vE '^[[:space:]]*//'; }
# How many lines come in on stdin.
count() { grep -c '' ; }
# One plist value, as JSON or raw text. Nothing if it isn't there. Dots in a
# key are escaped, because plutil splits its key path on them.
value() { plutil -extract "${2//./\\.}" "${3:-json}" -o - "$1" 2>/dev/null; }

# --- The Mac extension starts (#27, docs/notes/18-mac-extension-startup.md)
# Without Subsystems, every push on the Mac shows "New message".
MAC_PLIST=PondpingNotificationService-Info-macOS.plist
IOS_PLIST=PondpingNotificationService-Info.plist
[[ "$(plutil -extract NSExtension.Subsystems json -o - "$MAC_PLIST" 2>/dev/null)" == '["NSExtensionService_Subsystem"]' ]] \
  || fail "$MAC_PLIST: NSExtension needs Subsystems = [NSExtensionService_Subsystem], or no push on the Mac is rewritten (#27)."
grep -qF "\"INFOPLIST_FILE[sdk=macosx*]\": \"$MAC_PLIST\"" "$PROJECT" \
  || fail "$PROJECT: the Mac extension doesn't build with $MAC_PLIST (#27)."
grep -qF "\"INFOPLIST_FILE\": \"$IOS_PLIST\"" "$PROJECT" \
  || fail "$PROJECT: the extension doesn't build with $IOS_PLIST (#27)."
[[ "$(plutil -remove NSExtension.Subsystems -o - "$MAC_PLIST" 2>/dev/null | plutil -convert json -o - - )" == "$(plutil -convert json -o - "$IOS_PLIST")" ]] \
  || fail "$MAC_PLIST and $IOS_PLIST may differ only in Subsystems (#27)."

# --- Entitlements (#12, docs/notes/11-push.md)
# The unit tests can't see these: the Keychain ones pass without the group.
APP_ENT=Pondping.entitlements
NSE_ENT=PondpingNotificationService.entitlements
for key in aps-environment com.apple.developer.aps-environment; do
  [[ "$(value "$APP_ENT" "$key" raw)" == development ]] \
    || fail "$APP_ENT: $key must be \"development\"; signing changes it for release (#12)."
done
[[ "$(value "$APP_ENT" com.apple.developer.usernotifications.time-sensitive raw)" == true ]] \
  || fail "$APP_ENT: priorities 4 and 5 need the time-sensitive entitlement (#12)."
for file in "$APP_ENT" "$NSE_ENT"; do
  [[ "$(value "$file" com.apple.security.application-groups)" == '["group.ca.pickysysadmin.Pondping"]' ]] \
    || fail "$file: the app and the extension share one App Group (#12)."
  [[ "$(value "$file" keychain-access-groups)" == '["$(AppIdentifierPrefix)ca.pickysysadmin.Pondping"]' ]] \
    || fail "$file: the app and the extension share one Keychain group, or the extension can't sign in (#12)."
  grep -qF "\"CODE_SIGN_ENTITLEMENTS\": \"$file\"" "$PROJECT" || fail "$PROJECT: nothing is signed with $file (#12)."
done

# --- No iCloud (#20, principle 1)
for file in "$APP_ENT" "$NSE_ENT"; do
  grep -qE '<key>[^<]*(icloud|ubiquity)' "$file" && fail "$file: no iCloud entitlement; storage is local only (#20)."
done
[[ "$(code '\bModelConfiguration\(' | count)" == "$(code 'cloudKitDatabase: \.none' | count)" ]] \
  || fail "Every ModelConfiguration needs cloudKitDatabase: .none, or SwiftData may sync it (#20)."
hits="$(code 'import CloudKit|NSUbiquitousKeyValueStore|url\(forUbiquityContainerIdentifier|cloudKitDatabase: \.[^n]')"
[[ -z "$hits" ]] || fail "No iCloud; storage is local only (#20):\n$hits"

# --- Nothing a publisher names is fetched on sight (#5, #7)
# An icon would tell its host when the message was read. check-network-rules.sh
# catches a URLSession read, but not this.
hits="$(code '\bAsyncImage\b')"
[[ -z "$hits" ]] || fail "AsyncImage fetches without a tap, so a publisher learns when a message is read (#5):\n$hits"

# --- A host is shown one way (#98, #115, docs/notes/73-foreign-names.md)
# `host()` and `host(percentEncoded:)` don't agree on an escaped or
# international one. check-origin-rules.sh covers the other spellings (#121).
hits="$(code '\.host\(' | grep -vE '\bSelf\.host\(')"
[[ -z "$hits" ]] || fail "Show a host with WebOrigin.shown or URL.shownDestination (#115, #121):\n$hits"

# --- A row is built off the main actor (#104, #120,
# docs/notes/77-markdown-columns.md). Building one can parse markdown, and a
# publisher decides how slow that is. Only MessageRow.rows may.
TEXT=Pondping/Features/Messages/MessageText.swift
[[ "$(code '\bMessageRow(\.init)?\(|\.map\(MessageRow\.init' | count)" == 1 ]] \
  && section "$TEXT" 'static func rows[(]' '^    }' | grep -qF 'MessageRow(message)' \
  && grep -B1 -F 'static func rows(' "$TEXT" | grep -qF '@concurrent' \
  || fail "Build rows with MessageRow.rows, which is @concurrent, never MessageRow( (#120)."

# --- Settings go through SettingsStoring (#107, docs/notes/68-settings-domain.md)
# UserDefaults answers from launch arguments too, so one could set the relay.
hits="$(code '@AppStorage\b|\bUserDefaults(\.standard|\()|defaultAppStorage' \
  | grep -vE '^Pondping/Features/Settings/SettingsStoring\.swift:|UserDefaults\.standard\.removePersistentDomain\(')"
[[ -z "$hits" ]] || fail "Read settings through SettingsStoring (#107):\n$hits"

# --- Critical alerts are asked for only by the reader's toggle (#15,
# docs/notes/13-critical-alerts.md). Apple was told so.
ENV=Pondping/App/AppEnvironment.swift
SIDEBAR=Pondping/Features/Subscriptions/SubscriptionSidebarView.swift
[[ "$(code '\.criticalAlert\b' | count)" == 1 ]] \
  || fail "Only PushRegistrar.requestCriticalAlertAuthorization may ask for .criticalAlert (#15)."
section Pondping/Push/PushRegistrar.swift 'func requestCriticalAlertAuthorization' '^    }' | grep -qF '.criticalAlert]' \
  || fail "PushRegistrar.requestCriticalAlertAuthorization no longer asks for .criticalAlert (#15)."
[[ "$(code '\brequestCriticalAlertAuthorization\(' | grep -v 'func ' | count)" == 1 ]] \
  && section "$ENV" 'func setCriticalAlerts' '^    }' | grep -qF 'requestCriticalAlertAuthorization(' \
  || fail "Only AppEnvironment.setCriticalAlerts may call requestCriticalAlertAuthorization (#15)."
[[ "$(code '\bsetCriticalAlerts\(' | grep -vE 'func |setCriticalAlerts\(false,' | count)" == 2 ]] \
  && section "$ENV" 'func setCriticalAlerts' '^    }' | grep -qF 'setCriticalAlerts(true,' \
  && section "$SIDEBAR" 'presenting: pendingCriticalAlerts' '} message:' | grep -qF 'environment.setCriticalAlerts(true,' \
  || fail "Only the sidebar's confirmation may turn critical alerts on (#15)."

# --- Shortcuts that would delete by accident (#16, #42, #62)
# A menu's key equivalent fires before a text field sees the key.
MENU=Pondping/App/AppCommands.swift
hits="$(code '\.keyboardShortcut\(' | grep -E 'modifiers:' | grep -vE '\.(command|control|option)')"
[[ -z "$hits" ]] || fail "A shortcut without ⌘, ⌃ or ⌥ takes the key from text fields (#16):\n$hits"
hits="$(code '\.keyboardShortcut\(\.(delete|deleteForward|space|return|escape)|\.keyboardShortcut\("\\u\{')"
[[ -z "$hits" ]] || fail "⌫, Space, Return and Esc belong to text fields and lists (#42):\n$hits"
[[ -n "$(section "$MENU" 'private var topicMenu' '^    }')" ]] || fail "$MENU: topicMenu has moved; update this check (#62)."
section "$MENU" 'private var topicMenu' '^    }' | grep -qF '.keyboardShortcut(' \
  && fail "$MENU: the Topic menu has no shortcuts: Mark All as Read there doesn't ask, and Unsubscribe is easy to hit (#62)."
delete="$(section "$MENU" 'Button[(]"Delete"[)]' '^        }')"
[[ -n "$delete" ]] || fail "$MENU: Message > Delete has moved; update this check (#42)."
[[ "$delete" == *.keyboardShortcut* ]] && fail "$MENU: Message > Delete has no shortcut (#42)."

# --- A tap that launches the app is heard (#13)
# The system delivers it straight after launch, before any view runs.
DELEGATE=Pondping/App/AppDelegate.swift
installs=$(( $(section "$DELEGATE" 'func applicationWillFinishLaunching' '^    }' | grep -cF 'NotificationRouter.shared.install()') \
  + $(section "$DELEGATE" 'willFinishLaunchingWithOptions' '^    }' | grep -cF 'NotificationRouter.shared.install()') ))
[[ $installs == 2 && "$(code 'NotificationRouter\.shared\.install\(\)' | count)" == 2 ]] \
  || fail "$DELEGATE: install NotificationRouter in willFinishLaunching, on the Mac and on iOS (#13)."
section "$ENV" '^    init[(]' '^    }' | grep -qE 'router\.listen +\{' \
  || fail "$ENV: init attaches the notification handler; a background launch draws no view to do it (#13)."

# --- A glance at Control Centre keeps the streams (#6, #113,
# docs/notes/05-sync.md). Stopping them would poll every server on the way back.
# What leaveFront() does is AppWiringTests'.
ROOT=Pondping/App/RootView.swift
phases="$(section "$ROOT" 'onChange[(]of: scenePhase[)]' '^        }' | uncommented)"
[[ "$phases" == *'case .background: environment.leaveFront()'* && "$phases" == *'default: break'* && "$phases" != *inactive* ]] \
  || fail "$ROOT: .background calls leaveFront(), and .inactive does nothing (#6)."
[[ "$(code '\bleaveFront\(' | grep -v 'func ' | count)" == 1 && "$(code '\bstopLive\(' | grep -v 'func ' | count)" == 1 ]] \
  || fail "Only .background may call leaveFront(), and only leaveFront() may stop the streams (#6)."

# --- The order of the extension's steps (#12, #13, #101, #106, #113). The file
# isn't in the unit-test target. Each pattern is the steps in order.
SERVICE=PondpingNotificationService/NotificationService.swift
rewrite="$(section "$SERVICE" 'private static func rewrite' '^    }' | uncommented)"
[[ "$rewrite" == *'AttachmentTemporaryFiles().removeLeftovers('*'PondpingSchema.container('* ]] \
  || fail "$SERVICE: clear what a killed run left before anything can return early (#101)."
[[ "$rewrite" == *'handler.handle('*$'\n        await NotificationActions.register(rewritten.category)\n'*'rewritten.apply(to:'* \
  && "$(print -r -- "$rewrite" | grep -cF 'rewritten.apply(to:')" == 1 ]] \
  || fail "$SERVICE: register the category, and wait for it, before applying the content, or the buttons are missing (#13)."
# Before the first cancellation check, so running out of time doesn't skip it.
[[ "$rewrite" == *'rewritten.apply(to:'*$'\n        StoreChangeSignal.post()\n'*'Task.isCancelled'*'loader.load('*'defer { StoreChangeSignal.post() }'* ]] \
  || fail "$SERVICE: post StoreChangeSignal after the message is stored, and again after its attachment, or the app's list is stale (#12)."
# A promise to Apple: docs/notes/13-critical-alerts.md, rule 11.
gate="$(section "$SERVICE" 'private static func criticalAlertGate' '^    }' | uncommented)"
[[ "$gate" == *'await UNUserNotificationCenter.current().notificationSettings()'*'return CriticalAlerts.Gate('*'optedInSubscriptionIDs: preferences.criticalAlertTopics,'* ]] \
  || fail "$SERVICE: read the opted-in topics after waiting for the system's setting, so an opt-out during it counts (#106)."
[[ "$rewrite" == *'criticalAlerts: { await criticalAlertGate(preferences) }'* && "$(code '\bcriticalAlertGate\(' | grep -v 'func ' | count)" == 1 ]] \
  || fail "$SERVICE: hand PushHandler the gate as a closure, so it's read after the fetch (#106)."

# --- Both processes use the one alert record (#119, docs/notes/76-alert-record.md)
# Without it in the app's store, a trimmed or removed message can be critical again.
[[ "$rewrite" == *'SwiftDataStore(modelContainer: container, alerted: .appGroup())'* && "$rewrite" == *$'\n            alerted: .appGroup(),\n'* ]] \
  || fail "$SERVICE: the store and PushHandler both need AlertedMessages.appGroup() (#119)."
[[ "$(code 'let alerted: AlertedMessages\? = if case \.appGroup = wanted, failure == nil \{ \.appGroup\(\) \} else \{ nil \}' | count)" == 1 \
  && "$(code 'SwiftDataStore\(modelContainer: built, alerted: alerted\)' | count)" == 1 ]] \
  || fail "$ENV: the real store needs AlertedMessages.appGroup() (#119)."

# --- A flood of the extension's signals reloads once a second (#70, #113)
[[ "$(code 'extensionReload = CoalescedReload\(minimumInterval: \.seconds\(1\)\)' | count)" == 1 ]] \
  || fail "$ENV: extensionReload needs its 1 s gap; any app can post the signal (#70)."

# --- The privacy manifests say what the code does (#18,
# docs/notes/90-app-store-submission.md). App Store Connect refuses a build that
# calls one of these APIs undeclared. The extension compiles some of the app's
# files, so its own manifest declares what those call too.
APP_PRIVACY=Pondping/Resources/PrivacyInfo.xcprivacy
NSE_PRIVACY=PondpingNotificationService/PrivacyInfo.xcprivacy
nse_files=(${(f)"$(grep -oE '^ *"[A-Za-z]+(/[A-Za-z]+)+\.swift"' "$PROJECT" | tr -d ' "' | sed 's|^|Pondping/|')"} $NSE/*.swift)
(( ${#nse_files} > 10 )) && [[ -z "$(ls "${nse_files[@]}" 2>&1 >/dev/null)" ]] \
  || fail "$PROJECT: can't read the extension's file list; update this check (#18)."
for rule in \
  'FileTimestamp:contentModificationDate|creationDate(Key)?\b|\.modificationDate\b|fileModificationDate|\b[fl]?stat(at)?\(|getattrlist' \
  'DiskSpace:volumeAvailableCapacity|volumeTotalCapacity|systemFreeSize|systemSize\b|\bf?statv?fs\(' \
  'SystemBootTime:systemUptime|mach_absolute_time' \
  'ActiveKeyboards:activeInputModes' \
  'UserDefaults:\bUserDefaults\b'; do
  category="NSPrivacyAccessedAPICategory${rule%%:*}"
  pattern="${rule#*:}"
  [[ -z "$(code "$pattern")" ]] || grep -qF "<string>$category</string>" "$APP_PRIVACY" \
    || fail "$APP_PRIVACY: declare $category; the app uses it (#18)."
  [[ -z "$(grep -hE "$pattern" "${nse_files[@]}" | uncommented)" ]] || grep -qF "<string>$category</string>" "$NSE_PRIVACY" \
    || fail "$NSE_PRIVACY: declare $category; the extension uses it (#18)."
done
# The relay keeps the push token and the topic hashes, so the label isn't
# "Data Not Collected".
for type in DeviceID OtherDataTypes; do
  grep -qF "<string>NSPrivacyCollectedDataType$type</string>" "$APP_PRIVACY" \
    || fail "$APP_PRIVACY: declare NSPrivacyCollectedDataType$type; the relay stores it (#18)."
done

if (( failures > 0 )); then
  print -u2 "\n$failures settled decision(s) undone. See docs/notes/70-unpinned-decisions.md."
  exit 1
fi
print "settled decisions: ok"
