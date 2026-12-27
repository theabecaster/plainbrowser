# The lost page's flight: its numbers and why (2026-12-26, lane `lost-page-2`)

The error page's plane floated: a slow, low climb, then an even glide. The flight now has the usual shape of
one-tap flying games: a tap sets the same upward speed however fast the fall, the climb is over in about 0.3 s, the fall
keeps speeding up, and the nose shows it.

## The numbers

`LostPageFlight.Rule`, in units of a world 598 high (from the ground to the top).

| | Before | Now | Why |
|---|---|---|---|
| Gravity | 400 | 1200, 2 heights per s² | A fall speeds up where it can be seen, not after the round |
| A tap | 155: 5 % of the height | 350: 8.5 % of the height | A kick to be felt, and small enough to aim with |
| Time to the top of a climb | 0.39 s | 0.29 s | The rhythm of tapping: a tap every 0.6 s holds a height |
| Top falling speed | 115 | 460 | Waiting costs height at once; still slow enough to catch |
| Ground speed | 72 to 120 | 135 to 160 | A gap every 1.5 to 1.3 s, with only mild growth |
| Gaps | 164 to 106 | 200 to 152, 33 to 25 % of the height | Wider, because the plane now moves faster in them |
| From one gap to the next | at most 44 | at most 110 up or down, 205 along | There is somewhere to fly to, and always time to get there |
| Nose | up 20°, to -26° | up 24°, held until the plane falls, then with the speed to -76° | The picture says what the speed is |
| First kick | from the middle of the page | from the ground to 45 % of the height | One rule from the first moment, and time to look ahead; a tap in it takes nothing away |

A lower world (a phone on its side, 375 units) has gravity, kick, fall and steps in proportion. The part of a gap
that the plane itself fills stays, as the plane does not get smaller.

## Simulated players

The first plays as someone new, the second as someone who knows the game: each tap comes 0.25 or 0.2 s after it is
decided, for where the plane will be by then, with an error of 26 or 14 units and 0.06 or 0.035 s (one spread).
400 runs each, gaps passed:

| Screen | New: median, best tenth | Used to it: worst tenth, median, best tenth, most |
|---|---|---|
| Upright phone, small phone, open Duo, iPad | 4, 11 | 4, 17, 34, 57 |
| Phone on its side | 4, 11 | 3, 15, 35, 62 |

Passable: every state a player could reach, a tap or none 30 times a second, was followed through 12 runs of 40
strips on each screen. After every gap hundreds of different ways were still open. `LostPageFlightTests` repeats a
shorter form of both.

## The touch

The plane's outline was compared with its drawn paper at every pose. The old one stood out by up to 4 units above
the back and past the nose. The new one lies 1 to 4 units inside the paper and turns with it, so it fits at every tilt.
