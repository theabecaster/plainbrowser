# In-app notices: research and design (1.0.1)

A push that arrives while Plain is in front shows nothing today. This is what Plain should show instead, what other apps do, and why ours is as it is. Status: built; the lead chose *Paper* on 2026-12-22.

## What others do

Read from source code on 2026-12-22 where a source is named. Slack, Discord, WhatsApp and Instagram are closed: only what their help pages or their users say is listed, and "not verified" means nobody here has tried it.

| App | Place and size | Time | Tap | Swipe up | Pull down | Hold | Several | Haptic and sound | Not shown when |
|---|---|---|---|---|---|---|---|---|---|
| **Telegram** [1] | Top, under the status bar or island, 8 pt from the sides, radius 24, 40 pt picture, 2 lines | 5 s; stops under the finger | Opens the chat | Leaves past 5 pt or 200 pt/s | Past 20 pt or 300 pt/s: grows into the **real chat** over the app | None in the code read | The new one replaces the old | One impact at the pull's threshold; sound on, vibration off by default, both settings | Its chat is on screen; app locked; muted |
| **Signal** [2] | The system's banner | System | System | System | System's reply | System's | System | Quieter sound; at most 2 in 5 s | Its chat is on screen |
| **Element X** [3] | The system's banner | System | System | System | System | System | System | System | The app's rule says so |
| **Mattermost** [4] | Top, 2 lines | 5 s, not paused | Opens the channel | Leaves past 20 pt | Nothing | Nothing | Old one leaves (0.3 s), then the new one | None in the code read | Not verified |
| **Rocket.Chat** [5] | Top, 1 line, a close button, half width on tablets | 3 s | Opens the room | Leaves | Nothing | Nothing | Library's queue | None; VoiceOver announcement | Its room is open; in a call |
| **WhatsApp** [6] | A banner for a message in another chat; style, sound and vibration are settings | Not verified | Not verified | Not verified | Not verified | Not verified | Not verified | Settings | Not verified |
| **Discord** [7] | Top | Not verified | Opens the channel | Leaves; users ask for a haptic there | Not verified | Users complain it closes the notice | Comes back with each message | None (asked for) | A switch turns all of it off |
| **Slack** [8] | Its help describes preferences, not the banner in the app | Not verified | | | | | | Sound a setting | |
| **Instagram** | One user's report of message banners while scrolling, nothing official | Not verified | | | | | | | |
| **iOS itself** [9] | Top | Short, then leaves | Opens the app | Dismisses | Not described | "View a notification and perform quick actions" | Grouped by thread | One notification haptic and sound | The app in front says so |

**Apple's guidance** [10]: in front, "present the information in a way that's discoverable but not distracting or invasive"; never a second notification for one thing; no app name or icon in it; nothing sensitive that others could see. On haptics [11]: keep them for cause and effect, and avoid overusing them.

**Apple Design Award winners**: none of those looked at publishes how it shows a message in the app, so they are used for craft, not for this pattern. Flighty (2023, Interaction): "so well that it feels almost boringly obvious" [12]. (Not Boring) Habits (2022): 3D, sound and haptics are spent on a press the person makes on purpose, never on something that happens to them [13]. Things: rows handled "as if they were physical objects" [14].

**What we take**
1. Telegram's best idea: a held notice becomes the real chat, not a copy of it. Plain's is the same screen Messages shows, so every control works.
2. The richness belongs to the hand. Arrival is quick and calm; depth and light show when it is touched.
3. What people complain of (Discord): it covers the top buttons, it comes back with every message, a hold closes it, and it makes no haptic when thrown away. Ours sits clear of the controls where they are at the top, updates in place, and answers the hold and the throw.

## What Plain shows

The push path decides, once. The card reads the notification iOS hands the app after the extension has judged it (`willPresent`), with its words, so there is no second set of rules; `InAppNoticeRules` can only take away.

| Push | In the app now | With the card |
|---|---|---|
| Message, reply, reaction, countdown set | Nothing | Card, the push's words |
| Mention or reply to you in a group, muted or not | Nothing | Card |
| A friend's "Mentioned you" (Site Comments) | Nothing | Card; a tap opens the comment as its notification does |
| Friend request | Nothing | Card; tap and hold both open the request |
| A site claim's answer ("nytimes.com is yours to manage.") | Its state read again | Card without the title "Plain"; tap and hold both open the site's comments |
| "New message" the extension could not open | Nothing | Its own message's words, found by the push's place in the chat. After 2 s without it, the chat's name and "New message"; the words take its place if they come while it shows. Nothing for a message that is read, unsent or from someone blocked, or in a chat this phone does not have |
| Countdown at zero | System banner, with its sound and buttons | The same: one form, never both |
| Account notice | Its own toast | The same: no card |
| Clear, unsend, blocked asker | Nothing | Nothing; a card that is up leaves when its chat has nothing unread |
| Public replies in Site Comments | No push exists | Nothing |

| Where the person is | Card |
|---|---|
| Browsing, a sheet up, the tab gallery | Yes, above it |
| In that chat; on the chat list | No: it is already there |
| Private browsing | "New message", no name, no picture, on the private ground |
| Screen recorded, mirrored or shared | The same neutral words |
| Show Previews is Never | The same neutral words |
| Private tabs locked, the update intro, first run | No: that screen is the whole task. The unread mark has it |
| Video or page in full screen | No: it is the one place people ask not to be interrupted |
| Typing an address or a search | It waits, up to 20 s |
| Typing in a page or a chat | Yes, unless the caret is where the card would be: then it waits up to 20 s, and goes if the caret comes to it |
| Notifications off for Plain, or Deliver Quietly | No: same answer the person gave the push |
| Several windows | Only the active one with the keys |

**Behaviour.** A sticker put on the page (below), 12 pt under the clock (4 pt was too close to the top edge: owner, 2026-12-23), or under the top band where the controls are on top (iPad, unfolded Duo), in the middle of the page: beside a side pane or a sidebar, of what is left for it. While the page's appearance question hangs under that band, the sticker lies under the question, and no question comes while a sticker is there. Over the tab switcher, in the middle of the window; a tap, Open or a link there closes the switcher first. At most 420 pt wide. 4 s, 6 s for a second line, 12 s with VoiceOver or Switch Control; the time stops under a finger or VoiceOver's focus. A chat's next message changes its card in place. Another chat's card follows after 2.5 s; two wait at most, and the unread mark has the rest. Anything delivered before the person came back to Plain is the unread mark's.

| Hand | Result |
|---|---|
| Tap | The chat, as its notification opens it: beside the page where Messages lives there |
| Throw up | Leaves at the speed it was given |
| Hold, or pull down | Grows into the chat: the message in full with what came before, the reply field, reactions on a held bubble, Mute with its four times, Open |
| Outside the held chat | Puts the keyboard away, then closes. The draft is kept |

**Haptics**, in the app's tokens.

| Moment | Token | Why |
|---|---|---|
| Put on | A `HapticFigure` of two: soft and firm as its first edge touches, rigid and light as its last corner sticks. Only if its push would have sounded. While a toast is speaking, one `tap` once it has finished | The push rules already make a run of messages sound once |
| Finger down | None | It gives under the finger |
| Flicked off before the point | `close` | It peels off, once |
| Falls off by itself | None | Nobody touched it, and a phone on a table must not tap |
| Hold opens; pull or push passes its point | `threshold` | A new outcome under the finger |
| Back over the point | `selection` | As every gesture in Plain |
| Let go | None | The threshold already said it |
| Reply sent, reaction | The chat's own | Same screen |
| Sound | Never | Plain is silent in front today, and a card in view does not need one |

**Looks tried**, on the way: *Paper* (an opaque card on a hinge, Core Animation), *Glass* (the app's toast material), *Fold* (a note that unfolds) and *Sticker*. The owner saw Paper and Sticker as films and chose Sticker (2026-12-22). Only its code is left.

## Never two at once with the phone

- **For one event**: iOS asks Plain first whenever Plain is in front, and shows nothing when the answer is nothing. Plain then shows its card. Going to the back, iOS shows its own and never asks. The one gap is a push that is answered in front as Plain leaves: the card goes with the app, and the unread mark and badge have it.
- **Another app's banner**: iOS does not tell an app that one is on screen, and an app cannot draw over it. It covers our card for its few seconds. We cannot avoid that, only make sure ours never needs to be on top.
- **A call, Control Center, Notification Center**: when the scene stops being active Plain knows, and the card leaves. Whether every call banner does this is to be proved on a phone.
- **Dynamic Island and the Duo's clock corner**: the card starts below the safe area, so it never touches either.
- **Focus**: Plain cannot read it without a permission. iOS does not say whether a Focus is why a push is quiet, so a card can show during one. It is silent then if the push was.

## Cases we could have missed

| Case | Answer |
|---|---|
| The message is unsent, read elsewhere or its chat muted while the card is up | The card leaves within a quarter second |
| The app takes the message before the extension can open it | That message's words are used, never another unread one's |
| The chat is hidden or Hide Media is turned on after the push was judged | Judged again: the message it is about shows as "New message", others keep their words. A push that cannot say which message it is about stays "New message" |
| The push is for an account signed out since | Nothing |
| 40 messages in a group | One card, updated; one haptic |
| Reading the card as it changes | Words cross over in place, and the time starts again |
| Finger already coming down on a page button as the card arrives | The card has the touch from the moment it shows, so a finger can catch it on its way in (owner, 2026-12-22), but a tap before it lies still does nothing: it was meant for the page. A finger already down stays the page's |
| Rotating, folding, resizing with a card up | It is placed again; to test |
| A menu or alert is open | Card shows above; to test that it does not close the menu |
| Text at the largest sizes | Picture goes, words stay, up to the accessibility extra-large size |
| Right to left | Mirrored |
| The keyboard is up in a page when the person holds the card | It goes down; the held chat brings its own when its field is tapped |
| A post or link in the held chat | The chat closes and it opens in a tab |
| The chat disappears while held | It closes |
| Wrong tap | Nothing is marked read by the card; only the chat on screen reads |

## The sticker

One sheet bent on the GPU (`NoticeStickerMotion`, `NoticeStickerShader`), lit as the splash's paper is. The words are drawn once on the main thread, their paper made on another, and every frame on the renderer's own. It is drawn only while something moves. What all stickers share is built when a launch's first notice comes: on an iPhone 14 Pro that takes 0.19 s, and the first sticker shows 0.36 s after its push instead of 0.21 s (2026-12-23). Nobody can see that wait, so nothing is built ahead.

| Moment | What happens | Why |
|---|---|---|
| Comes | Bent, as something just peeled from its backing sheet. The edge where the words begin touches first (0.12 s), the rest is smoothed on along a line that runs to the far side (0.36 s), and the last corner sticks (0.45 s). Its shadow closes in front of the line | How a hand puts one on. The name is down first, so it is read first |
| Stays | Flat, and nothing is drawn | The words are the point, and the GPU rests |
| Ages, the last 1.3 s of its time | Two corners and a stretch of one long edge dry and curl a little, in small uneven steps, each starting when it likes. The rim dulls a touch; the words stay flat | Old glue gives here and there, never evenly |
| Its glue fails | Silent. The peel runs from the dry places, faster and faster (0.5 to 0.7 s); the last corner holds a moment (0.2 to 0.4 s of that) and the sheet swings on it; then it falls, the air tipping it, and is off a phone's screen in about 0.75 s. Solid all the way. The page has the touches from the moment the glue fails; the next chat's sticker comes once the last corner has let go | Paper whose glue gave up, and then gravity (owner, 2026-12-23) |
| Something else needs its place (the caret comes under it, its chat is read elsewhere) | It goes up at once, as if thrown | Falling over what is being typed would be in the way |
| Finger on it | It gives by about a point, and its time waits. If it was ageing it is flat and fresh again in 0.12 s, and stays at least 2.5 s more. Newer words do the same | It is stuck to something, and a finger presses it on again |
| Swiped up or aside | Its far edge comes up and moves with the finger point for point; past 24 pt up, 60 pt aside or with a flick it goes; let go early and it lies down again. The threshold ticks are the card's; a flick too quick for them is one light peel (`close`) | Peeling is what one does to a sticker |
| Pulled down or held | The chat, as on the card | One meaning for each gesture |
| Newer words from the same chat | They cross over on the same sticker | A new sticker for each message would be noise |
| Dark | The same light sticker, a little dimmer | A real one does not turn grey |
| Reduce Motion | It fades in flat, does not age, and fades out | The words are the point |
| Increase Contrast | A dark line along its cut | White on a white page has no edge |
| No Metal, or its picture not made within a second | The same sticker as a still view, faded | Never a message lost for a drawing |

The leaving is a small simulation, not poses (`NoticeStickerPaper`): a grid of 33 x 7 points with paper's stiffness, weight and damping, held by glue that wears and breaks under load. It is solved once, off the main thread, as the ageing begins (about 25 ms on a Mac), and each frame reads its points and bends the same mesh over them. A seed decides which corners go first, the steps and the drift, so no two leave alike. In Low Power Mode the same solution is read at 60 frames a second instead of 120: fewer moments of one fall, not a shorter or simpler one.

What the photos of real stickers gave (Flickr, through Openverse; studied, none copied): the uncut white border has a thin bright edge toward the light and a dark one away from it; the shadow is a hairline where the sheet is stuck and wide and pale where it stands off; a lifted corner rolls round one line and shades itself; the back is a dull grey, not the front's color; no two lie quite level. Left out on purpose: stains, tears, dirt and creases.

## Sources

1. Telegram-iOS, `NotificationItemContainerNode.swift`, `NotificationContainerControllerNode.swift`, `ChatMessageNotificationItem.swift`, `ApplicationContext.swift`: https://github.com/TelegramMessenger/Telegram-iOS
2. Signal-iOS, `NotificationPresenterImpl.swift`: https://github.com/signalapp/Signal-iOS
3. Element X iOS, `NotificationManager.swift`: https://github.com/element-hq/element-x-ios
4. Mattermost, `app/screens/in_app_notification`: https://github.com/mattermost/mattermost-mobile
5. Rocket.Chat, `app/containers/InAppNotification`: https://github.com/RocketChat/Rocket.Chat.ReactNative
6. https://faq.whatsapp.com/655426345948308/ and https://imore.com/how-control-whatsapp-notificationsalerts
7. Discord's feedback forum (search extracts; the pages refuse automated reading): https://support.discord.com/hc/en-us/community/posts/360043282991, https://support.discord.com/hc/en-us/community/posts/360032335411
8. https://slack.com/help/articles/201355156
9. https://support.apple.com/guide/iphone/view-and-respond-to-notifications-iph6534c01bc/ios
10. https://developer.apple.com/design/human-interface-guidelines/notifications
11. https://developer.apple.com/design/human-interface-guidelines/playing-haptics
12. https://developer.apple.com/news/?id=970ncww4
13. https://developer.apple.com/news/?id=9ab1g4r3
14. https://9to5mac.com/2017/05/18/things-3-mac-iphone-ipad-watch/
