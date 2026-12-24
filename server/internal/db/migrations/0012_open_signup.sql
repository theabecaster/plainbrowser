-- Open sign-up (docs/decisions.md, 2026-12-05, "Messages: Apple only, no
-- invite gate"): anyone can create an account with Sign in with Apple. The
-- gate is off in every environment, existing databases included; the
-- account cap (max_accounts) still applies. The gate's machinery stays, so
-- the owner can turn it back on with
-- UPDATE settings SET invite_gate = true.
ALTER TABLE settings ALTER COLUMN invite_gate SET DEFAULT false;
UPDATE settings SET invite_gate = false;
