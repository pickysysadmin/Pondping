# Quick Look and remote resources in attachments (#53)

The first security audit (2026-12-15) raised O-001 as a fact only a device run could settle.
`AttachmentSection` hands a downloaded attachment to `.quickLookPreview`. A publisher controls
that file. If it's HTML or SVG pointing at remote images, stylesheets, fonts or scripts, and
Quick Look fetched them when the reader opened the preview, the publisher's server would learn
that the reader opened it, their IP address, and when. Apple's documentation for
`QLPreviewController` and `QLPreviewPanel` doesn't say either way.

## The answer: Pondping's previews load nothing remote

Settled on 2026-12-16. A real ntfy server (2.38.3, the official Docker image) ran on the Mac's
LAN address. Two attachments were published to a throwaway topic, `probe.html` and `probe.svg`,
which ntfy typed as `text/html` and `image/svg+xml`. Their subresources pointed at a separate
listener on the Mac, which logged every request: plain `http` on one port, and raw TCP on
another to catch `https` attempts, which can't complete a handshake there but still show up as
connections. Nothing left the LAN, and no third-party service was involved.

The HTML used `<img>` over `http` and `https`, `<link rel=stylesheet>`, `<script src>`, CSS
`@import`, `@font-face`, a CSS `background-image`, an `<iframe>`, a `<video>`, and an inline
`fetch()` plus `document.write`. The SVG used `<image href>`, `<image xlink:href>`, an `https`
`<image>`, `<use href>`, CSS `@import` and a `url()` fill, a `foreignObject` `<img>`, and an
inline script `fetch()`.

| Where | How opened | Rendered | Requests to the listener |
|---|---|---|---|
| iPhone 17 simulator, iOS 27.3 | Pondping's Open (`QLPreviewController`, a `QLWKWebViewController`) | As a page: text drawn, every image a placeholder, no script output | **None** |
| macOS 27.3 | Pondping's Open (the Quick Look panel) | The same | **None** |
| macOS 27.3 | `qlmanage -p` from Terminal | The same page | **Every non-script resource**, `https` included, with a Safari user agent; no scripts |

So inside the app, on both platforms, Quick Look shows HTML and SVG with remote loads and
JavaScript blocked. `qlmanage` is an unsandboxed system tool, and its Quick Look does fetch.
That's why the result has to come from inside Pondping: a check in Terminal would have given the
wrong answer. Pondping never opens attachments that way.

No code changed. Not tested on a physical iPhone or iPad. The simulator and the Mac agree, and
a device runs the same Quick Look web view, but it wasn't measured there.

## If it changes

This rests on the OS, not on Pondping's code, and there's no automated test. A UI test would
need a listener and a real preview, more than the suite carries. Re-check it after a major OS
release, or if Apple changes how Quick Look renders web content. The probe takes a few minutes:
publish the two files to a local ntfy, open each in Pondping, and watch the listener. If a
platform starts fetching, the fix is to stop handing `text/html`, `image/svg+xml` and other web
content types to Quick Look. Offer Share instead (and "Show in Finder" on the Mac). The other
choice is a `WKWebView` with JavaScript off and a content rule list that blocks every load,
which is more code for a rare kind of attachment.

## Found along the way

A stand-in server used 11-character message IDs, and real ntfy answers
`400 invalid since parameter` to a malformed `since=`. Pondping's catch-up has no fallback for
that, so the topic stopped catching up while it still showed as connected. A real ntfy server
answers a well-formed ID it doesn't know with its whole cache, so a reset or replaced server
is fine. The 400 case is filed as #58.
