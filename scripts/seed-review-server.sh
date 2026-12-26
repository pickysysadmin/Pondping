#!/bin/zsh
#
# Fills the App Review ntfy server with sample messages (#18), so a reviewer who
# signs in finds something to read. Run it right before each submission.
#
# The server keeps a message for three days, and a review can start later than
# that. So this also schedules messages one, two and three days ahead (three is
# ntfy's limit), which leaves something to read for about six days. Run it again
# if a review takes longer.
#
# It needs .env: the server and admin token the live tests use, plus
# PONDPING_REVIEW_USER and PONDPING_REVIEW_PASSWORD. It publishes as the
# reviewer, so it also proves that the sign-in in the review notes works. It
# never prints the server's name or a credential.
#
set -eu
cd "$(dirname "$0")/.."
set -a; . ./.env; set +a
server="${TEST_RUNNER_PONDPING_LIVE_SERVER%/}"

# The sign-in goes to curl on stdin, so it's never in the process list.
publish() { # topic, then curl arguments
  local topic=$1; shift
  print -r -- "user = \"$PONDPING_REVIEW_USER:$PONDPING_REVIEW_PASSWORD\"" \
    | curl -fsS -m 30 -o /dev/null -K - "$@" "$server/$topic"
  print "  $topic"
}

backup='All **4 jobs** finished in 18 minutes, and every archive passed its check.

> 1.4 TB free on the backup drive, about seven months at this rate.

- Off-site copy starts at **22:00**
- The oldest snapshot, `2026-w38`, is removed on Sunday

## Jobs

| Job | Size | Time |
|---|---|---|
| Photos | 212 GB | 9 min |
| Documents | 38 GB | 4 min |
| Databases | 6 GB | 3 min |'

print "Now:"
publish home -H "Title: Parcel at the side gate" -H "Tags: package" --data-binary "The doorbell rang at 20:41. A parcel was left by the gate."
publish home -H "Title: Garage door left open" -H "Tags: warning" -H "Priority: 4" --data-binary "It has been open for 20 minutes and nobody is home."
publish home -H "Title: Washing machine is done" -H "Tags: basket" --data-binary "The cotton cycle finished at 9:35."
publish servers -H "Title: 3 updates ready to install" -H "Tags: package" -H "Priority: 2" --data-binary "web-01 needs a restart afterwards."
publish servers -H "Title: Certificate renewed" -H "Tags: lock" --data-binary "*.example.com is valid for another 90 days."
publish servers -H "Title: Disk almost full on nas-01" -H "Tags: rotating_light" -H "Priority: 5" --data-binary "/var is at 94%. The largest folder is /var/log, at 31 GB."
publish backups -H "Title: Nightly backup finished" -H "Tags: white_check_mark" -H "Markdown: yes" \
  -H "Actions: view, About ntfy, https://ntfy.sh" --data-binary "$backup"
publish pond-camera -H "Title: Movement at the pond" -H "Tags: camera" -H "Filename: goose.png" \
  -H "Message: One visitor by the reeds, just after sunrise." -T Pondping/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png

print "Scheduled, one to three days ahead:"
for hours in 24 48 71; do
  publish home -H "Title: Washing machine is done" -H "Tags: basket" -H "Delay: ${hours}h" --data-binary "The cotton cycle finished."
  publish servers -H "Title: Certificate renewed" -H "Tags: lock" -H "Delay: ${hours}h" --data-binary "*.example.com is valid for another 90 days."
  publish backups -H "Title: Nightly backup finished" -H "Tags: white_check_mark" -H "Markdown: yes" -H "Delay: ${hours}h" --data-binary "$backup"
done
print "Seeded. Sign in as the reviewer once more before submitting."
