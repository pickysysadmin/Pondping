# Text that reorders its surroundings (#93)

**Since #115** (`73-foreign-names.md`), `ForeignName` does the cleaning described here, line breaks and
length included. `removingBidiControls` and `boundedName` are gone. The label is now the confirmation's
message and the host its title, and a name the reader typed is cleaned when read back.

Written 2026-12-21. A follow-up to #86, whose second check noted that bidi override
characters got through `boundedName`.

## The problem

Unicode's embedding, override and isolate characters (U+202A–202E and U+2066–2069) change
the order in which the letters around them are shown. In a short name somebody else chose,
that misleads the reader:

- **Attachment names:** `invoice<U+202E>fdp.html` is shown as `invoicelmth.pdf`, in the
  message view and in notifications. The file on disk was never affected:
  `AttachmentFiles` builds its name and extension from allowed characters only.
- **Action labels:** the confirmation before an `http` action was already safe, because the
  label (the dialog's title) and the host (its message) are separate texts. The status line
  afterwards is one string, `<label>: the server redirected to <host>, …`, so a label could
  garble the host in it.
- **Topic names** from a subscribe link or an account import.

## What's done

`String.removingBidiControls` (`Networking/UntrustedText.swift`) removes those nine
characters. It runs in:

- `AttachmentSnapshot.init`, which every view and notification reads the name from. A name
  with nothing left becomes "attachment".
- `NtfyAction`'s two initializers, for the label only. A `copy` action's value and an `http`
  action's request are used as sent.
- `NtfyAccount.boundedName`, for links and account import.

The first two run when a stored message is read back, so messages stored before this are
covered with no migration.

## What's left alone

- **U+200E, U+200F and U+061C.** They are plain direction marks that Arabic and Hebrew text
  uses, and they don't override the order of other letters.
- **Message titles, bodies and tags.** They're the publisher's own content, shown as sent.
- **Names the reader types.**

## Tests

`ReorderedTextTests`: all nine characters, ordinary right-to-left text kept, and each of the
three paths. With the filter switched off, every one but the "kept" test failed.

G5 in `THREAT-MODEL.md` states the rule and N11 records that message text is left alone (both
approved by Eric). The link, attachment and action label tests carry G5's tag.
