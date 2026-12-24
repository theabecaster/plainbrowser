# WebKit: a fixed element stays at an earlier obscured top

A bug report for Apple, written 2026-12-16 and **not sent**: the owner decides whether it goes to
Feedback Assistant. The case in Plain: docs/feedback.md, "WebKit: a page's fixed header one step
behind the bar".

## Summary

`WKWebView.obscuredContentInsets.top` is changed every frame while the page scrolls (an app bar
that collapses with the scroll). Sometimes, after the last change, a `position: fixed; top: 0`
element stays where an earlier value put it, about 1 pt lower, although
`obscuredContentInsets.top` reads back the final value. It stays there until the next change of
the insets or the next scroll.

## Environment

- Xcode 27.2 (27B52), iOS 27.2 simulator, iPad Pro 13-inch (M5), landscape.
- Seen only on a heavily loaded Mac (load average 68 to 150). Not tried on a device.

## Steps to reproduce

1. A `WKWebView` filling a view controller, loading the page below.
2. The app keeps a bar over the page's top. While the user scrolls down, the bar collapses from
   82 pt to 62 pt tall, following the scroll offset. Every frame, the app sets
   `webView.obscuredContentInsets.top` to the bar's current height. Nothing else changes: no
   scroll-view insets, no frame change, no layout.
3. Drag the page up twice so the bar collapses fully, and lift the finger. The last value set is
   `62.0`.
4. Read the frame of the fixed header (its accessibility frame, or `getBoundingClientRect()` in
   the page plus the obscured top).

```html
<!doctype html>
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<style>
  body { margin: 0; font: 17px -apple-system; }
  header { position: fixed; top: 0; left: 0; right: 0; height: 48px; background: #c0392b; color: white; }
  main { padding-top: 48px; }
  p { margin: 16px; }
</style>
<header>Fixed Header</header>
<main><!-- 80 paragraphs of text --></main>
```

## Expected

The fixed header's top is at the final obscured top, 62.0 pt, once the scroll and the changes
have stopped.

## Actual

In 7 of 21 runs on the loaded Mac (0 of 6 on an idle one) the header's top was 63.047 to
63.054 pt. In the 4 of them measured again, it stayed there for at least 2.5 s. In the one run
where both values were read (through a debug label in the app, every 0.2 s), the app had set
62.000 last and `obscuredContentInsets.top` read 62.000. The other runs put the header at 62.0.
Setting 62.0 again does nothing, since the value is unchanged.

## Notes

- Likely, not measured: the 1.05 pt is the bar's height one frame before its end (a spring settling into 62).
- A guess, not verified: the last inset change comes during an unstable scroll update, and the
  stable update that should place the fixed layers again does not follow when the main thread is
  slow.
- Plain's test, `StickyHeaderTests.testFixedHeaderFollowsTheBarBesideTheSidebar`, measures it
  with `-PlainObscuredProbe` (Debug) and reports this case by name instead of failing.
