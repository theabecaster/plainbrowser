-- App Review's sign-in (docs/decisions.md, "App Review: the review accounts"; docs/messages-auth.md
-- §4A "Review sign-in"). Only an address marked here, by the owner's `plain-server review` command,
-- accepts the fixed review code, so the code can never sign in to a real person's account even if
-- the setting names their address. Additive and safe during the deploy overlap: the old build never
-- reads the column, and every row it inserts gets false, which the new build treats as an ordinary
-- address.
SET LOCAL lock_timeout = '5s';

ALTER TABLE email_identities ADD COLUMN review boolean NOT NULL DEFAULT false;
