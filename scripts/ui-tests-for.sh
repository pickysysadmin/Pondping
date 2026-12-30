#!/bin/zsh
#
# Which UI tests cover the files named on stdin, for `scripts/run-tests.sh changed`.
# Prints one `PondpingUITests/Class` or `PondpingUITests/Class/test` a line, and
# nothing if no screen is involved. docs/notes/87-tests-before-a-commit.md says why.
#
#   git diff --name-only | scripts/ui-tests-for.sh
#
# The first pattern that matches a file decides, so put exceptions first. A new
# file under Features/, App/ or Design/ that has no line of its own gets the basic
# set, so forgetting to add one here tests too little of it but never nothing.
#
set -u
cd "$(dirname "$0")/.."

# About a minute and a half: launch, move around, add a server, read a message.
BASIC=(
  LaunchTests
  NavigationTests/testSelectUnreadThenATopicThenOpenAndCloseSettings
  ServerFlowTests/testAddServerThenSubscribe
  MessageFlowTests/testOpenAMessageThenMarkAllReadAndToggleTheFilter
)
# The accessibility audit is slow, so only the part with the screen in it, and at
# the largest text size, where layouts break.
AUDIT_MAIN=AccessibilityTests/testMainScreensPassTheAuditAtTheLargestTextSize
AUDIT_SHEETS=AccessibilityTests/testAddServerAndSubscribePassTheAuditAtTheLargestTextSize

typeset -aU picked
while IFS= read -r file; do
  case "$file" in
    # A changed UI test runs its own class. The shared helpers get the basic set.
    PondpingUITests/UITestSupport.swift) picked+=($BASIC) ;;
    PondpingUITests/*Tests.swift)
      # Deleted, it can't run.
      [[ -f "$file" ]] && picked+=("${file:t:r}") ;;

    # Messages
    Pondping/Features/Messages/HTTPActionSheet.swift) picked+=(MessageFlowTests) ;;
    Pondping/Features/Messages/(AttachmentView|AttachmentTextView).swift) picked+=(AttachmentTests) ;;
    Pondping/Features/Messages/(MessageDeleter|UndoBanner).swift) picked+=(DeleteTests) ;;
    Pondping/Features/Messages/AllReadMarker.swift) picked+=(LastReadTests SidebarMarkAllReadTests) ;;
    Pondping/Features/Messages/(MessageListView|MessageListModel|RowFrameTracker|MessageOrder).swift)
      picked+=(LastReadTests DeleteTests MissedMessagesTests $AUDIT_MAIN
        PerformanceTests/testScrollingTheLargeTopicStaysResponsive
        MessageFlowTests/testOpenAMessageThenMarkAllReadAndToggleTheFilter) ;;
    Pondping/Features/Messages/*)
      picked+=(AttachmentTests $AUDIT_MAIN MessageFlowTests/testAnHTTPActionAsksBeforeSending
        MessageFlowTests/testOpenAMessageThenMarkAllReadAndToggleTheFilter) ;;

    # Sidebar, servers and subscriptions
    Pondping/Features/Subscriptions/(SubscriptionSidebarView|SidebarModel).swift)
      picked+=(NavigationTests SidebarSelectionTests SidebarMarkAllReadTests MuteTests PriorityInboxTests $AUDIT_MAIN) ;;
    Pondping/Features/Subscriptions/PriorityInbox.swift) picked+=(PriorityInboxTests) ;;
    Pondping/Features/Subscriptions/LinkDestination.swift) picked+=(LinkTests) ;;
    Pondping/Features/Subscriptions/SubscriptionManager.swift) picked+=(ServerFlowTests) ;;
    Pondping/Features/Subscriptions/*) picked+=(ServerFlowTests LinkTests $AUDIT_SHEETS) ;;

    # Settings, onboarding, tips
    Pondping/Features/Settings/*) picked+=(SettingsTests RetentionTests $AUDIT_MAIN) ;;
    Pondping/Features/Onboarding/*) picked+=(OnboardingTests AccessibilityTests/testOnboardingPassesTheAudit) ;;
    Pondping/Features/Support/*) picked+=(TipJarTests) ;;
    # Mac only, and Mac UI tests need Eric at the machine.
    Pondping/Features/MenuBar/*|Pondping/App/(AppCommands|LoginItem).swift) ;;

    # The app around the screens
    Pondping/App/QuickAction.swift) picked+=(QuickActionTests) ;;
    Pondping/App/AppDelegate.swift) picked+=(QuickActionTests NotificationTapTests) ;;
    Pondping/Push/(NotificationRouter|NotificationActions).swift) picked+=(NotificationTapTests) ;;
    Pondping/Networking/NtfyLink.swift) picked+=(LinkTests) ;;
    Pondping/Design/*) picked+=($BASIC SidebarSelectionTests $AUDIT_MAIN $AUDIT_SHEETS) ;;
    Pondping/Features/*|Pondping/App/*|Pondping/Persistence/Models.swift) picked+=($BASIC) ;;
    # A build setting, entitlement or resource can stop the app from launching.
    Pondping.xcodeproj/*|*.plist|*.entitlements|*.xcassets/*|*.xcstrings|Pondping/Resources/*)
      picked+=(LaunchTests) ;;
    # Sync, storage, networking, push and attachments: the unit tests cover them.
    *) ;;
  esac
done

# A whole class covers its own tests.
for name in $picked; do
  class="${name%%/*}"
  [[ "$name" == */* ]] && (( ${picked[(Ie)$class]} )) && continue
  # A name that no longer exists selects no test, and a run of no tests looks green.
  source="PondpingUITests/$class.swift"
  if [[ ! -f "$source" ]] || { [[ "$name" == */* ]] && ! grep -q "func ${name#*/}()" "$source"; }; then
    print -u2 "scripts/ui-tests-for.sh names $name, which doesn't exist. Fix its table."
    exit 1
  fi
  print "PondpingUITests/$name"
done
