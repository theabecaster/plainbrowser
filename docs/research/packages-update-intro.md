# Packages: the update intro

**Built** 2026-12-18 (lane `tracking-codes`; `docs/decisions.md`, "Packages' update intro"). The
second instance of `update-intro.md`, which holds the mechanism (who, when, presentation,
keyboard, layout, motion, music, launch cost, signposts). This doc holds what is Packages' own.
The feature: `tracking-codes.md`.

## Purpose

Owner, 2026-12-18: "A new reusable what's-new intro for Packages with the FULL onboarding look,
feel and sound. Reuse FeatureUI/Intro, MessagesService+UpdateIntro and Soundtrack. Shown once per
id. Do NOT change onboarding except to add Packages as one entry in its smaller-features list."

## 1. The instance

### 1.1 Declaration

```swift
extension UpdateIntro {
    static let packages = UpdateIntro(
        id: "packages-2026-12",
        sequence: 2,
        slides: [.packages],
        ships: true,   // no off switches (owner, 2026-12-11)
        eligibility: PackagesUpdateEligibility())
}
```

Declared after Messages' intro (`UpdateIntros.declared`): it never replaces it. A device that
has not seen Messages' intro sees that first, and Packages' on a later launch; each once.

### 1.2 Eligibility (`FeatureUI/Intro/UpdateIntroPackages.swift`)

| Part | Rule |
|---|---|
| `mightShow()` | True: nothing about packages is in memory before the first frame |
| `check()` | One row of the saved packages from the main (Personal) profile's database, the one the launch already opens (`PackagesUpdateProbe.live(database:)`, wired in `SceneDelegate+UpdateIntro.swift` after the first frame). A saved package: `.notNeeded("saved")`. None: `.show`. Not open or an error: `.notNow("store")`. Unwired: `.notNow("store")`, never a showing to someone who may have packages |
| `stillDue()` | True. No in-memory mirror of every window's packages exists, and a save needs a chat or a page that the splash covers |

Other profiles' databases are not read: opening them during the splash would cost the launch. Someone
whose only packages are in another profile sees the intro once. No feature writer: a save marks
nothing; the next cold launch's check finds it.

### 1.3 Test arguments

The mechanism's (`update-intro.md` §2.5). Under `-PlainRespectUpdateIntroSeen` and
`-PlainUpdateIntroDue real` the real read runs against the run's isolated database, which holds no
package, so it answers `.show` (no network, unlike Messages' check).

## 2. The slide (`FeatureUI/Intro/IntroPackagesStep.swift`)

Informational: no buttons of its own. One slide, so no rings and no Skip; Done is the way out
(`.resolve`, the intro's one `success`).

- **Window:** a band (`IntroLayout.isBand`), so the picture keeps its room on the Duo's outer
  screen; the sun at 0.94.
- **Headline:** `DisplayText` "Packages, *tracked*".
- **Demo** (`PackagesDemo`), the real pieces drawn in SwiftUI: a friend's bubble "Your shoes
  shipped! 1Z999AA10123456784" with the code underlined; under it the package strip in
  `ChatPackageStripView`'s look (a `paperCard` capsule with a hairline, "UPS" semibold, the code in
  monospaced secondary ink truncated in the middle, `shippingbox` in ink); then the saved
  package as Packages lists it ("Shoes", "UPS · code", the open-the-carrier's-page glyph). No
  status: live status was dropped by the owner on 2026-12-18.
- **Motion:** 1 s after it arrives the glyph turns `shippingbox.fill` in the accent (a symbol
  replace), and the card rises in (`IntroMotion.enter`). It plays once (`IntroModel.packagesDemoPlayed`); a fold rebuilds
  it at its end. **Reduce Motion:** the end at once, still. Signpost `intro.packagesDemo`.
- **Line:** "Tap a tracking number to open the carrier's page, or save it with a name."
- **Fit:** the phone layout is a `ViewThatFits`: near the window when it fits, else one scroll
  view (the largest text sizes, the Duo's outer screen at large sizes), like Browse for Me. The
  demo caps at `.xxxLarge`, as the other demos. **Wide and regular layouts:** the headline and the
  line in the words column, the demo as the picture (`IntroWideSteps.swift`).
- **VoiceOver:** the headline is a heading; the demo is one element with its example label.
- **Music:** the update ladder's rung 4 (one slide); no cues of its own. **Haptics:** none of its
  own, as the other informational steps.

## 3. Strings

"New in Plain" and "Done" are the mechanism's.

| Where | English | Spanish |
|---|---|---|
| Headline | Packages, *tracked* | Paquetes, *rastreados* |
| Line under the demo | Tap a tracking number to open the carrier's page, or save it with a name. | Toca un número de rastreo para abrir la página de la paquetería, o guárdalo con un nombre. |
| Demo bubble | Your shoes shipped! | ¡Ya enviaron tus zapatos! |
| Demo card's name | Shoes | Zapatos |
| Demo, VoiceOver | Example: a tracking number in a chat, saved with a name. | Ejemplo: un número de rastreo en un chat, guardado con un nombre. |
| Onboarding row title | Packages, Tracked | Paquetes rastreados |
| Onboarding row line | Tracking numbers in chats open the carrier's page. | Los números de rastreo en los chats abren la página de la paquetería. |

"UPS" and the code are not translated.

## 4. Tests

**Unit** (`FeatureUITests/UpdateIntroTests.swift`): `PackagesUpdateEligibilityTests`: every
`check()` outcome with doubles, unwired waits, the live read against an in-memory database (empty
shows, one saved package is not needed, no database is not now), `mightShow` and `stillDue`.
`UpdateIntrosHistoryTests`: Packages is sequence 2 and current, Messages' id stays first, it ships.
The fixtures test covers `-PlainUpdateIntroFixture messages`.

**UI** (`PlainUITests/Features/Launch/UpdateIntroTests.swift`): `testPackagesDoneEndsInTheSearch`
(the slide, no Skip, no Not Now, the demo, two shots apart, Done into the focused search); the
splash, last-tab and touch tests close with Done. The Messages slide's sign-in test runs on the
fixture. Feature map: `intro` (every Intro file) and `packages` (the step and its eligibility).

**Matrix:** `scripts/matrix.sh --quick --rows 17,se,max,duo-outer,duo-inner,ipad-mini
-only-testing:PlainUITests/UpdateIntroTests/testPackagesDoneEndsInTheSearch`, light and dark; the
onboarding row with `IntroTests` on `se` and `duo-outer`.
