# Markdown bodies that backtracked (#47)

The first security audit (2026-12-15, at `274c33e`) found that bare-URL repair
(`MarkdownDocument.repairBareURLs`, #31) was quadratic in the length of a word. A
`text/markdown` body of `x:// ` followed by one long run of letters made the unanchored
regex

```
([A-Za-z0-9\\]??)((?:[A-Za-z][A-Za-z0-9+.\-]*:\/\/|[Ww][Ww][Ww]\\?\.)(?:\\<|[^\s<])*)
```

try a scheme at every letter, run to the end of the word looking for `://`, and backtrack.
Swift's `Regex` has no literal-prefix search to skip that. Measured on a Mac with `-O`:
1 KB took 0.05 s, 4 KB 0.43 s and 8 KB 1.7 s, so 64 KB takes about two minutes and the
1 MiB stream line limit takes hours. The repair runs for every list row's preview on the
main actor, in the detail view, and in the notification extension, so one message could
freeze the app at every launch (the iPad and Mac Unread list loads at launch) and use up
the extension's time. Finding F-1034a3e996.

## A linear scan instead of the regex

`BareURL` (in `MarkdownDocument.swift`) finds the same matches in one pass. It doesn't cap
the input: a cap would either cut real long URLs or still leave a quadratic cost under it.
It goes through the text one run of scheme characters (`[A-Za-z0-9+.-]`) at a time.

- A scheme ends at the first character that isn't a scheme character, so a scheme can only
  start in a run that `://` follows, at the run's first letter. The regex's backtracking
  could never find another start.
- Otherwise, `www.` or `www\.` can start anywhere in the run. `w` is a letter, so it can
  never come before the first letter.
- The character in front joins the match (marking it glued, so it's left as it is) when
  it's in `[A-Za-z0-9\\]` and lies after the previous match. That's what the lazy `??`
  group did. A letter in front is part of the scheme instead (`xhttp://`), so only a digit
  or a backslash glues a scheme. Anything in the class glues `www`.
- The URL runs to whitespace (`Character.isWhitespace`, as `\s` does) or `<`, unless a
  backslash escapes the `<`. The next search starts there.

`BareURL.isWhole` replaces `wholeMatch(of:)` for the linked-run check. The small regex that
unescapes inside a URL found this way is fixed-length, so it stays.

**Checked against the regex.** `MarkdownBacktrackingTests` keeps the old regex as a
reference and compares match positions on 20,000 seeded random strings. The strings are
built from the pattern's characters plus CRLF, a decomposed `é` and non-ASCII spaces. A
million unseeded strings found no difference while this was being written. The same suite
times five 64 KB adversarial bodies through the list preview, the detail view and the
extension's path: at most 0.33 s each in a Debug build on the iPhone simulator, against a
budget of 3 s and a one-minute time limit.

## The rest of the pipeline is linear

Timed at 64 KB and at 1 MiB with `-O`, Foundation's markdown parser takes 0.05–0.09 s for
1 MiB. `NSDataDetector` takes 0.65–1.6 s for 1 MiB, 15 times its 64 KB time for 16 times
the text. Only the detail view links URLs; list previews and the extension pass
`linkingURLs: false`. That's left as it is.
