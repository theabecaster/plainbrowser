# Pending help articles

Help for features whose code is on a branch that has not reached dev. Nothing here is compiled
into the app or linted; it does not ship.

Each folder is named for its branch. When a lane merges, it moves its files into `docs/help`
(a file with an id that exists there replaces it), sets `since` to the build that ships it, runs
`zsh scripts/help-build.sh`, then the help lint and eval, and deletes its folder here.
