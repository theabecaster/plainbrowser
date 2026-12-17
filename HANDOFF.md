# fix-chat-list-scroll (hotfix hunt, 2026-12-17)

Owner (b97, Duo folded, outer screen): starting on a website, the page's scroll froze, the bar's
swipe up did nothing while the Tabs button worked, later the Messages list was static; a restart
fixed it. Twice.

## Proven so far
- The Messages list itself scrolls on dev e31e61185: MessagesListOrderTests/testALongListScrollsToItsLastChat
  passes on iPhone 17 and duo-outer (build/fix-chat-list-scroll-proof/m1).
- PanSurvivalTests (switcher by Tabs and by swipe, sideways swipes, pull to refresh, Messages twice
  with a chat, relaunch) pass on duo-outer: drags never died (m2).
- With every bridged completion dropped (-PlainDropBridgedCompletions, Debug), the same moves keep
  drags working (m2, testDiagnoseDroppedCompletions): the bridged-completion family does not
  reproduce this.

## Tools added (diagnosis)
- `-PlainGestureProbe` (Debug): element `gesture.probe`; value = shell flags, hit-test chains at
  three points, disabled/active gesture recognizers, scroll views that can't scroll, layer
  animations, large views with interaction off.
- `-PlainDropBridgedCompletions` (Debug, diagnosis only; remove before merge).

## Next
- m3: page sheet, Settings, field open/cancel/tap-out, text selection, pinch, link menu with the
  taught swipe up, relaunch with a kept store.
