# Acknowledgements

Pondping uses no third-party packages. This file credits code and logic it borrows. The
in-app About and Acknowledgements screen (#9) shows the same credits.

## ntfy-ios

<https://github.com/binwiederhier/ntfy-ios>

The ntfy API client (#3) follows ntfy-ios's `ntfy/Utils/ApiService.swift` for the request
shapes and response parsing: polling with `since`, fetching a single message by ID,
newline-delimited JSON, and the Basic auth header. Pondping's version is rewritten for
async/await and extended with streaming.

The critical-alert decision (#15) follows ntfy-ios pull request 59: the publisher's
explicit `apple.critical` flag wins, priority 5 is critical only when the publisher didn't
set it, and the volume comes from `apple.volume`.

```
MIT License

Copyright (c) 2022 Copephobia

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

The Notification Service Extension (#12) follows ntfy-ios's
`ntfyNSE/NotificationService.swift` (`handlePollRequest`): match the push to a
subscription, fetch the message by its poll ID, store it, and rewrite the notification,
keeping the generic text if anything fails. The badge as the unread count comes from
ntfy-ios pull request 24. Pondping's version is rewritten around its own store and the
Pondping relay's payload.

The emoji table in `Pondping/Resources/EmojiAliases.json` (#7) is derived from ntfy-ios's
`ntfy/Assets/emojis.json`, which is gemoji's database (below), cut down to `alias → emoji`.

## gemoji

<https://github.com/github/gemoji> (MIT)

The tag-to-emoji table (#7) is gemoji's alias list.

```
Copyright (c) 2019 GitHub, Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## ntfy

<https://github.com/binwiederhier/ntfy> (Apache-2.0 or GPL-2.0)

No ntfy server code is copied. Pondping reimplements three behaviours to match the server
exactly: the topic-name rule (`topicRegex`), the topic hash sent upstream
(`forwardPollRequest`), and the `since` values (`parseSince`). Its tests check the topic
hash against the values asserted in the server's own `server_test.go`.
