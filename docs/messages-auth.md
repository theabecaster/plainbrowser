# Messages: auth contract

Status: spec, draft 1 (2026-12-04). Plan `docs/research/messages.md` §13 item 2. Phase 0, docs
only. Server: Go standard library plus `pgx`. App: AuthenticationServices and CryptoKit, no
dependencies.

## 1. Purpose

Exact rules for who may act as an account on the Messages server:

- Sign in with Apple: token checks, the code exchange, revocation, Apple's server notices.
- Passkeys (WebAuthn) on the Go server: challenges, registration, sign-in, the byte checks.
- Accounts and handles: creation, the invite gate, handle rules, reserved names, changes.
- Re-authentication, and linking or removing a second sign-in method.
- Sessions: tokens, storage, sliding expiry, revocation.
- Rate limits for every auth endpoint.
- Account deletion at the auth layer.
- Sign-in from the Share extension, and the Plain Dev and TestFlight builds against the `dev` and
  `prod` services.

Every MUST names its test in §13 or a proof in §14.

Out of scope, with the hand-off point:

- **Account key and device enrollment** belong to `messages-protocol.md`. Auth ends when it
  returns a session token. The session is then *unbound* (§7.2). The protocol's device
  enrollment endpoint binds it to the device it creates. Everything the account key signs is
  the protocol's.
- **Endpoint wire format** in general belongs to `messages-api.md`. That spec references §9
  of this one for the auth endpoints' bodies and does not restate them.
- **Moderation** (bans, tombstones, the invite policy numbers) belongs to `messages-moderation.md`.
  This spec enforces its gate and tombstone checks at sign-up.

## 2. Depends on

| Lane | Assumption |
|---|---|
| Wire (`messages-api.md`) | Base path `/v1`. JSON bodies, UTF-8. Binary fields are base64url without padding. The error body is `{"error": "<code>", ...extra fields}`; if the wire spec picks another error envelope, §10's codes and statuses move into it unchanged. `rate_limited` carries `retry_after_s` and a `Retry-After` header. |
| Protocol (`messages-protocol.md`) | The account id defined here (§6.1, a UUIDv4) is the "sender account" in signed bytes. Device enrollment (`POST /v1/devices` or its real name) requires an unbound session and binds it (§7.2). The protocol defines what happens to a device whose session was revoked by sign-out (§7.5): it stops being routed, its queue rows and push tokens are deleted, and senders learn it is gone. The client publishes a device list without the device before it signs out, when the account key is present. |
| Moderation (`messages-moderation.md`) | Invite codes: 12 Crockford base32 characters from 60 random bits, single use, 7-day life, stored hashed; members hold up to 3 active codes and mint up to 3 a week; the owner mints without limit; `max_accounts` (default 200 in the schema; 5,000 in production from 2026-12-09) and `invite_gate` (on by default in `prod`); the away switch refuses redemption. Ban tombstones (HMAC of the Apple subject, hashes of passkey credential ids) are checked at sign-up (§6.3). Banned accounts get `account_banned`. The review page signs in with a passkey on origin `https://api.plainbrowser.com` (§5.6). Changes this spec asks of moderation: tombstone tags use §6.3's exact bytes (an HMAC for passkeys too, not a plain hash);  a ban restricts sessions rather than deleting them (§7.3);this spec is the authority for the tag bytes; moderation's "hashes of the passkey credential ids" are these HMAC tags. The ops sign-in page may send `script-src 'self'` and runs with the auth pool (§5.6). Moderation's hold, away and mint actions follow §6.6's lock order. Its invite attempt limits and one-row counter are used as written. |
| Operations (`messages-operations.md`) | The deletion list (bucket objects kept 35 days) and the job runner. Account deletion (§8) and every removal of a sign-in method (§5.5, §4.6) write their deletion-list object inside their transaction, after the grant is consumed and before anything is deleted (operations 6.2), so a database restore cannot bring back a deleted account or a removed method. Deletion leaves queues, conversations and attachments to that spec's `DeleteAccountData`. A restore deletes every session (operations 7.4). |
| UX (`research/messages-placement.md`) | One dialog is added after "Use a Passkey" finds no passkey (§5.1): "No passkey was used." with Create Passkey, Use Another Device, Cancel. Moderation places invite redemption "after the Apple or passkey sign-in and before the handle". For passkeys this spec asks for the code before the passkey is created (§5.3), so a refused code never leaves an orphan passkey in the user's Keychain. The Apple path keeps the plan's order. |

## 3. Environments and identifiers

| | `dev` | `prod` |
|---|---|---|
| App | Plain Dev, `dev.abrahamgonzalez.plainbrowser.dev` | TestFlight and App Store, `dev.abrahamgonzalez.plainbrowser` |
| Share extension | `dev.abrahamgonzalez.plainbrowser.dev.share` | `dev.abrahamgonzalez.plainbrowser.share` |
| API host | `api.dev.plainbrowser.com` | `api.plainbrowser.com` |
| Passkey RP id | `dev.plainbrowser.com` | `plainbrowser.com` |
| WebAuthn origin (app) | `https://dev.plainbrowser.com` | `https://plainbrowser.com` |
| Associated domain | `webcredentials:dev.plainbrowser.com` | `webcredentials:plainbrowser.com` |
| Apple audiences, native endpoint | `dev.abrahamgonzalez.plainbrowser.dev` | `dev.abrahamgonzalez.plainbrowser` |
| Apple audience, web callback | none | the Services ID (phase 4, §4.7) |
| Invite gate | `invite_gate` setting, default on | on, lifted only by the owner |

Rules:

- The audience allowlist, RP id and origins are server configuration per environment, read at
  start. A service MUST refuse a token or assertion made for the other environment
  (`apple_audience`, `passkey_origin`). Test A3, P9.
- **Why a separate dev RP id.** Passkeys live in the user's iCloud Keychain, keyed by RP id.
  With one RP id, a tester's Passwords app holds dev and prod passkeys side by side and the
  system sheet offers both; a dev passkey offered to `prod` fails with `passkey_unknown`.
  `dev.plainbrowser.com` keeps them apart. The handoff fact "passkeys use
  `webcredentials:plainbrowser.com`" holds for `prod`.
- Each RP host serves `/.well-known/apple-app-site-association` over HTTPS, status 200,
  `Content-Type: application/json`, no redirect, containing only:
  `{"webcredentials":{"apps":["<TEAM_ID>.<app bundle id>","<TEAM_ID>.<share extension bundle id>"]}}`.
  No `applinks` section: Apple ignores universal links for an app with the default-browser
  entitlement, and Plain Dev, which lacks it, must behave like the shipped app. Whatever serves
  `plainbrowser.com` serves these files. Proof §14 (passkeys).
- Plain Dev MAY use `webcredentials:dev.plainbrowser.com?mode=developer` while the file is new,
  to skip Apple's CDN cache. TestFlight MUST NOT.
- The build carries its API host and RP id in its `Info.plist` from the XcodeGen setting
  `PLAIN_BUNDLE_SUFFIX`. No runtime switch exists.
- **Links.** Universal links never open Plain (handoff fact). Plain recognises
  `https://plainbrowser.com/...` when it loads one; the web page's button uses `plainbrowser://`.
  A `plainbrowser://` URL or a `plainbrowser.com` page MUST NOT carry a session token, nonce,
  challenge, authorization code or identity token. Only handles and invite codes travel in links
  (§6.3). Another app can claim the `plainbrowser://` scheme; an invite code is the most it can
  catch, and that code is single use. No auth flow uses a redirect URL in the app: both native
  APIs return in process.

## 4. Sign in with Apple

### 4.1 The app's request

- `ASAuthorizationAppleIDProvider().createRequest()`, `requestedScopes = [.fullName]`. Never
  `.email`: Plain does not want an address. The name, when Apple shares it, stays on the
  device and only seeds the handle suggestion. The app MUST NOT send it to the server.
- `request.nonce` = lowercase hex of SHA-256 over the UTF-8 bytes of the server nonce string
  (§4.2). The raw nonce is sent only to Plain's server.
- On success the app sends the identity token, the authorization code and the raw nonce to
  `POST /v1/auth/apple` (§9.2) at once. The code is valid for 5 minutes and is single use.
- On `ASAuthorizationError.canceled` the app returns to where the user was. Nothing is sent.

### 4.2 Nonces

- `POST /v1/auth/apple/nonce` returns a server nonce: 32 random bytes from `crypto/rand`,
  base64url (43 characters). The server stores SHA-256 of the 32 bytes, the purpose
  (`sign_in`, `reauth`, `link`), the session id when the purpose needs one, and an expiry 5
  minutes ahead.
- A nonce is claimed by `DELETE FROM auth_challenges WHERE hash = $1 AND kind = 'apple' AND
  expires_at > now() RETURNING purpose, session_id, ...` in its own short transaction, committed
  before any token check (§6.6). So a nonce is spent by its first use, whether the rest passes or
  fails, and no later rollback can restore it. Test A8.
- The purpose comes from the claimed row, never from the request body. A `reauth` or `link`
  nonce MUST be presented with the live session whose id it stores (`apple_nonce` otherwise).

### 4.3 Identity token checks

The identity token is a compact JWS. The server first claims the presented nonce (§4.2); no
such live nonce is `apple_nonce`. Then it MUST refuse the token unless
every check passes, in this order (the first failing check names the error):

| # | Check | Error |
|---|---|---|
| 1 | At most 4096 bytes; exactly three base64url parts; header and payload decode to JSON objects | `apple_token` |
| 2 | Header `alg` is exactly `RS256`. `none`, `HS256` and every other value are refused | `apple_token` |
| 3 | Header `kid` names a key in Apple's key set (§4.4) | `apple_token` (after the refetch rule) |
| 4 | RSASSA-PKCS1-v1_5 SHA-256 signature over `header.payload` verifies (`rsa.VerifyPKCS1v15`) | `apple_token` |
| 5 | `iss` is exactly `https://appleid.apple.com` | `apple_token` |
| 6 | `aud` is a string equal to one of the endpoint's allowed audiences (§3). An array is refused | `apple_audience` |
| 7 | `exp` > now − 60 s | `apple_expired` |
| 8 | `iat` ≤ now + 60 s and `iat` ≥ now − 600 s | `apple_expired` |
| 9 | `nonce_supported` is absent or `true` | `apple_token` |
| 10 | `nonce` equals lowercase hex SHA-256 of the presented raw nonce | `apple_nonce` |
| 11 | `sub` is a string of 1 to 255 bytes | `apple_token` |

- Check 8 is Plain's own freshness rule. It holds whatever lifetime Apple puts in `exp`, and
  with the single-use nonce it makes a replayed token useless.
- The server ignores `email`, `email_verified`, `is_private_email`, `real_user_status` and
  `transfer_sub`, and stores none of them. It stores `sub` only.
- An Apple identity is the pair (environment, `sub`). One Apple identity belongs to at most one
  account (unique index), and an account has at most one Apple identity.

### 4.4 Apple's key set

- Source: `GET https://appleid.apple.com/auth/keys`, 5 s timeout, body capped at 64 KB, TLS
  verified by the standard library.
- Accepted keys: `kty` `RSA`, `alg` `RS256` (or absent), `use` `sig` (or absent), modulus of
  2048 to 4096 bits, exponent 65537. Others are dropped.
- Cache: in memory, refreshed when older than 24 hours. A token whose `kid` is not cached
  triggers one refetch, at most once per 60 s across the process (one goroutine fetches; the
  others wait on it with the request's context). After the refetch the unknown `kid` fails.
- When a refresh fails, the cached set stays valid up to 72 hours after its last successful
  fetch. With no valid set, Apple endpoints answer `apple_unavailable` (503).
- The set is one value behind an `atomic.Pointer`; readers never lock.

### 4.5 The code exchange and the refresh token

Apple requires the app to revoke the user's tokens at account deletion (Guideline 5.1.1(v)).
That needs a refresh token, which only the code exchange gives.

- The server exchanges the authorization code when it creates an account with Apple (§6.2),
  when it links Apple (§5.5), and at every Apple sign-in, so the stored token is always the one
  from the latest authorization (a consent revoked and given again makes the old one dead).
- `POST https://appleid.apple.com/auth/token`, form fields `client_id` = the token's `aud`,
  `client_secret` (below), `code`, `grant_type=authorization_code`. 10 s timeout.
- The response's `id_token` MUST pass checks 1 to 8 and 11 with `aud` equal to the `client_id`
  used, and carry the same `sub`. Its `nonce`, when present, MUST equal the first token's.
- **One Apple operation per `sub` at a time.** Every code exchange with its adoption, and every
  revocation call with its row update, runs while holding the session-level advisory lock
  `pg_advisory_lock(<first 8 bytes of SHA-256("apple-sub\x00" ‖ environment ‖ "\x00" ‖ sub)>)`
  on a dedicated pooled connection, released when the step ends (at most the 10 s timeout plus
  one transaction). So an exchange and a revocation for one `sub` never overlap.
- **Exchange before the transaction.** The exchange is an outside call, so it runs before the
  account transaction, inside the per-`sub` lock. Its refresh token is first written, in its own
  committed transaction, to `apple_revocations` with state `held` and `due_at` = now + 10
  minutes. The account transaction that stores the token with the identity deletes every `held`
  row of that `sub` (they are superseded, not revoked). If that transaction rolls back or the
  process dies, the row becomes due.
- **A due row meets a live identity.** The revocation worker, under the per-`sub` lock, first
  checks whether an identity for that `sub` exists. If one does, it deletes the row without
  calling Apple: revoking it could end the live authorization, and Delete Account revokes the
  identity's own token later. Only a `sub` with no identity is revoked. So no token is ever
  untracked, and no cleanup kills a sign-in that succeeded. Two racing first sign-ins exchange
  one after the other; the loser finds the identity and signs in to it, and the newer refresh
  token replaces the stored one (the older is dropped, not revoked). Test A7, A12.
- **Failure.** Account creation and linking fail with `apple_unavailable` and create nothing;
  the user tries again with a fresh Apple sheet. A plain sign-in succeeds when the exchange fails:
  it keeps the stored token and tries again at the next sign-in.
- **Storage.** The refresh token is stored as is. Alone it is useless: using it needs the client
  secret, which needs Plain's private key. It is deleted when it is revoked.
- **Client secret.** A JWT signed ES256 with the Sign in with Apple key (`.p8`, PKCS#8 P-256,
  parsed with `x509.ParsePKCS8PrivateKey`). Header `{"alg":"ES256","kid":"<KEY_ID>"}`. Claims
  `iss` = team id, `iat` = now, `exp` = now + 3600, `aud` = `https://appleid.apple.com`,
  `sub` = the `client_id`. Minted per `client_id`, cached 50 minutes. `ecdsa.SignASN1` returns
  DER; the JWS needs raw `r‖s`, so the server converts it (§5.8, vector V7). The key id, team id
  and key come from environment variables, never the repo.
- **Revocation.** `POST https://appleid.apple.com/auth/revoke` with `client_id`,
  `client_secret`, `token` = the refresh token, `token_type_hint=refresh_token`. Revocations
  run from the `apple_revocations` outbox (§8), each row holding `sub`, `client_id`, the token,
  `state` (`held`, `due`) and `due_at`: retried at 1 min, 10 min, 1 h, 6 h, then every 24 h for
  7 days, then dropped and logged as `apple_revoke_gave_up` (no token in the log). HTTP 200 is
  success; 400 `invalid_grant` means already revoked and also counts as success.
- **Revocation before relinking.** Apple's revoke may end the whole authorization, which would
  kill a token issued later for the same `sub`, and a code issued before the revoke may die with
  it. So while a `due` row exists for a `sub` with no identity (after Delete Account or Apple
  removal), a sign-up or link with that `sub` answers `apple_busy` (503, `retry_after_s` 60) and
  moves the row's `due_at` to now. After the row is done the user signs in again with a fresh
  Apple sheet. Test A12.
- Each identity stores `authorized_at`, Apple's clock: on every successful Apple sign-in,
  re-authentication or link, `authorized_at = greatest(authorized_at, <identity token iat>)`, in
  the transaction that creates the session, whether or not the exchange succeeded. A notice
  delayed past a newer sign-in is therefore stale (§4.6). Test A14.

### 4.6 Apple's server notices

Apple posts account events to an endpoint set on the primary App ID (one per environment; the
lead sets it in the developer portal).

- `POST /v1/auth/apple/notifications`, body `{"payload": "<JWT>"}`, at most 8 KB.
- The JWT passes checks 1 to 6 of §4.3 against the native audiences, and now − 30 days ≤ `iat`
  ≤ now + 60 s. It MUST carry a `jti`. Its `events` claim is accepted either as a JSON object or
  as a JSON string holding one (Apple's documentation and observed payloads differ); it holds
  `type`, `sub` and `event_time`. Apple's examples show seconds and some payloads milliseconds:
  a value below 10^11 is read as seconds, otherwise as milliseconds. The proof (§14) captures a
  real payload, which becomes the fixture.
- **Replay and staleness.** The `jti` is inserted into `apple_notice_ids` (unique, kept 31 days)
  in the same transaction as the event's effects, under the account lock; a seen `jti` answers 200
  and does nothing, and a crash before commit leaves it unseen, so Apple's retry applies it. An
  event whose `event_time` is earlier than the identity's `authorized_at` is stale and ignored, so
  an old `consent-revoked` cannot undo a later sign-in. Both times are Apple's.
- `consent-revoked`: delete the stored refresh token (Apple revoked it) and revoke every session
  whose `auth_method` is `apple` (§7.5). The user can sign in with Apple again and reaches the same
  account, because `sub` does not change.
- `account-delete` (and `account-deleted`, the spelling in some Apple pages): delete the Apple
  identity (a method removal: it writes the `removed/` object of §5.5 first) and revoke its
  sessions. If the account has no passkey left, delete the account (§8), since nothing can ever
  sign in to it.
- `email-disabled`, `email-enabled` and unknown types: ignored.
- Answer 200 for any verified payload, including ignored types and unknown `sub`s; 400 for a
  payload that fails verification. The real payload shape is captured in the Sign in with Apple
  proof (§14) and kept as a fixture. Test A10.

### 4.7 The Services ID (phase 4)

Sign in with Apple outside iOS (Android, the web) uses a Services ID and a web redirect. It is
not built in phase 1. The rule now: a token whose `aud` is the Services ID is accepted only on
the web callback endpoint, and a token whose `aud` is a bundle id only on `POST
/v1/auth/apple`. The callback, its `state` and `response_mode=form_post` are specified when the
Android work starts. The Services ID is created then. Test A4 covers the separation once the
callback exists; until then the Services ID is simply not in any allowlist.

## 4A. Email sign-in (owner, 2026-12-05)

For people who do not want Apple: an email address and a 6-digit code, no password
(docs/research/messages-signin-flow.md is the flow). The address is a sign-in method beside Apple
(`email_identities`, one per account, one account per address). Server: `auth/email.go`,
`mail/`, migration `0013_email.sql`.

- **Normalising:** trimmed and lowercased; one `@`, a local part, a domain with a dot and no
  empty label, no spaces, control characters or `<>,;"\`, at most 254 bytes. Provider forms
  (dots, `+tags`) are not rewritten. Stored only so, and only to sign in and to send the one
  notice of a Start Fresh (wire §4D). Bans also cover the
  canonical form (review minor, 2026-12-05): the local part without its `+tag` on every domain,
  and on Gmail without its dots (`googlemail.com` as `gmail.com`). Creation checks both tags, and
  a ban writes both (`auth.CanonicalEmail`). Two accounts whose addresses share a canonical form
  share its tag; each ban keeps its own tombstone row of it (moderation 7.5).
- **`POST /v1/auth/email/start`** `{"email"}`, no session: makes a new code and sends it; 204. A
  new code replaces the address's last one of the same purpose (`email_codes`, one row per
  address and purpose, `email_purpose_codes`, migration `0015_prod.sql`; the old `email_codes`
  stays only for the build still serving during that deploy), so only the newest works, and a sign-in code
  never replaces a re-check code. The code is six uniform decimal digits, stored as HMAC-SHA256
  under the rate key (`plain-email-code-v1\0 email \0 code`), live 10 minutes, at most 5 tries.
  A second start within 30 seconds of the last is 429 `rate_limited` with `retry_after_s`, and
  counts against nothing. Limits (M21, 2026-12-05), each per address kept per purpose: 20 starts
  an hour per source address; 5 codes an hour and 10 a day per address mailed, checked first and
  counted only when a code is sent; and the service's daily send budget
  (`PLAIN_MAIL_DAILY_BUDGET`, default 90, under Resend's free 100 a day), past which start answers
  503 `email_unavailable` and sends nothing. `/readyz` shows `email_budget` from 80 % of it. A
  send that fails deletes the code and answers 502 `email_send_failed`; no mailer answers 503
  `email_unavailable`. A malformed address is 400 `email_invalid`.
- **`POST /v1/auth/email/finish`** `{"email", "code"}`: SignedIn like Apple (§9), 201 when the
  account was created, 200 for an existing one. The code row is locked, checked and deleted in
  the account's transaction, so a code signs in once. Wrong: 401 `email_code_wrong`, counted on
  the row (the fifth ends the code) and against the address, purpose and source address together
  (15 failures an hour; M21: a stranger's guesses never lock the owner out, and guessing stays
  bounded by 5 tries per code and the sends above) and the source address (§11's finish limits). Missing, expired, used up, or issued for another purpose:
  401 `email_code_expired`. New accounts go through §6.2 (cap, limits, tombstones; the tag is
  `plain-tombstone-v1\0email\0<address>`). Sessions carry `auth_method = 'email'`.
  `"allow_create": false` (the app's "Sign in again", review M10) finds an existing account or
  answers 404 `no_account`; the code stays usable. Absent means true.
- **Reauthentication** (Delete Account, §5.5's rules): `start` with `{"purpose": "reauth"}` and
  the session's bearer sends a code to the account's own address; `finish` with
  `{"purpose": "reauth", "code"}` and the bearer marks the session re-authenticated (204). A
  reauth code never signs in; an account without an address gets 403 `email_no_method`.
- **Deletion:** the address goes with the account (§8 step 3); a code still out is left to
  expire (10 minutes at most), so deletion never takes a code's row lock after the account's
  (finish takes them the other way). A used code stays as a dead row until the sweep, keeping the
  30-second resend wait. A restore deletes every code. A restore's removed method list (§8)
  matches the email tag too.
- **Review sign-in** (2026-12-07, decisions "App Review: the review accounts"; `auth/review.go`,
  migration `0024_review_accounts.sql`). App Review can't read an inbox of ours, so the addresses
  in `PLAIN_REVIEW_EMAIL` (the reviewer) and `PLAIN_REVIEW_TEAM_EMAIL` (the Plain Team bot) each
  take a fixed 6-digit code (`PLAIN_REVIEW_CODE`, `PLAIN_REVIEW_TEAM_CODE`) instead of an emailed
  one. Config refuses an address outside the web host's domain, a code that is one digit repeated
  or a straight run, and two equal codes. The flow is the email flow above (start then finish, 10
  minutes, 5 tries a code, the source and address limits, reauth for Delete Account), except:
  nothing is emailed and the service's send budget is not used; the code works only for an
  address whose `email_identities.review` is true, which only `plain-server review setup` sets
  (start answers 204 and stores nothing otherwise, and finish re-checks the mark in its
  transaction); a review code never creates an account (`allow_create` is forced false); each
  review address has one budget of 10 wrong codes a day across every source and purpose
  (`review_fail`, 429 `rate_limited` once spent; checked again and counted inside the finish's
  transaction, under the code row's lock; `plain-server review unlock` clears it). Every issue, sign-in, wrong code and lockout is
  logged with `kind: review_sign_in`, the role and the purpose, never the address or the code. An
  address that already belongs to a person's account is never marked, adopted or deleted by the
  command.
  **No code reaches Plain Team's account** (2026-12-16): while `PLAIN_TEAM_ACCOUNT` names an
  account, an address of that account takes no code for any purpose (sign-in, a new device, the
  re-check before Start Fresh, a device change or Delete Account). Start answers 204 as for an
  address nobody reads (the same limits are taken, a random code is stored and never sent, no
  email goes), and finish answers a right code as `email_code_expired`, re-checked inside its
  transaction. Only `POST /v1/auth/team` with the bot's secret signs in to it. With
  `PLAIN_TEAM_ACCOUNT` unset, the review flow is as above.
- **Mail:** `PLAIN_MAIL` is `resend` (Resend's API, `PLAIN_RESEND_API_KEY`, from
  `PLAIN_MAIL_FROM`, default `Plain <signin@plainbrowser.com>`), `log` (dev only: the log holds
  the codes) or `off`. Default: `resend` when the key is set, else `log` in dev and `off` in
  prod. `PLAIN_MAIL=resend` without a key refuses to start. The email (`auth.EmailCodeMessage`), dressed as Plain (owner, 2026-12-05): subject "123456 is
  your Plain code"; HTML on the app's paper (#FFF6E6) in its ink (#0A2133), reversed in dark mode
  (`prefers-color-scheme`), Plain's mark from the web host (`/brand/mark@2x.png`, 112 px, no other
  remote content), "Your Plain code" and the code in the serif face (New York, then Georgia) with
  lining figures, large and spaced; "It expires in 10 minutes."; "If you didn't ask for this,
  ignore this email."; a quiet footer "Plain · plainbrowser.com". Table-based and inline-styled
  for Apple Mail, Gmail and Outlook. The text part says the same, the code first, and ends with
  `@plainbrowser.com #123456` (the web host: `dev.plainbrowser.com` on dev), the domain-bound
  one-time-code format.
- **Dev:** `POST /v1/dev/email-code {"secret", "email"}` (dev route and secret, like
  `/v1/auth/dev`) answers `{"code"}`, the last code sent to the address by this process, so tests
  and the simulator can finish without a mailbox.

## 4B. The agents' account, @plain.dev (2026-12-17, plain-dev-cli)

The agents on the owner's Mac write to the owner, and read his replies, from one account,
`@plain.dev`, through the `plain-dev` CLI (`tools/plain-friends/agent*.go`;
`docs/decisions.md`, "plain-dev: agents write to the owner"). It is an ordinary Messages account
in everything but how it is made and how it signs in:

- **Made by the operator, once:** `plain-server agent setup plain.dev` makes an active account
  with the handle `plain.dev`, which handle rules 5 and 6 reserve, so nobody else can take it. It
  gets no email, no Apple or passkey sign-in, no keys and no friends. The command takes no other
  handle and refuses while `plain.dev` is live (active, or held by an account that still exists)
  or held for good (a hold with no end, as a banned account's deletion leaves); a handle held for
  a while after the account was deleted (`plain-dev forget`) is taken back for a new account. It
  prints only the account id.
- **Signed in by a secret only the Mac holds:** `POST /v1/auth/agent {"account_id",
  "device_id", "secret"}`. The CLI makes the 32-byte secret in the Mac's login Keychain and
  prints only `base64url(SHA-256(label "plain.agent.secret\0" || secret))`, which the operator
  sets as `PLAIN_AGENT_SECRET_HASH` beside `PLAIN_AGENT_ACCOUNT`. Unlike Plain Team, the server
  never holds the secret. The hash is compared in constant time.
- **Answers:** 200 `SignedIn` as the team sign-in answers (`messages-api.md` §3B): a live
  device of the account is bound at once, its earlier session ending; a device id never seen
  gets an unbound session, to publish the first identity or enroll. **Every refusal is the same
  401 `agent_sign_in_refused`**: a wrong secret or account, a short secret, a device that is gone
  or another account's, no device, a body that does not parse, a banned account, an account
  without the handle `plain.dev` (whatever `PLAIN_AGENT_ACCOUNT` names). The one exception is 429
  `rate_limited` past §11's two rows (every try counts, successes too, before anything is
  compared).
- **Revoke:** each session is bound to the hash it was made under (`auth_method` is `agent:` and
  the hash's first 8 bytes in hex; the hash is not a secret), and works only while the server
  holds that hash for its account, checked before anything else, its expiry included. So with
  either variable unset the route answers 404 and every session stops working; a new secret
  ends every older session for good; only the same hash set again brings them back. The server
  starts with one variable alone (then not checked further), so unsetting one is the whole revoke;
  `check-config` refuses one alone (exit 2), and prints `agent sign-in on` or `off` otherwise,
  never a value. A malformed value with both set stops the start, as every variable does.
- **No grant:** its sessions are made without the re-authentication grant a sign-in gives (§7),
  and the account has no method to re-authenticate with, so it can never link a sign-in method
  or Start Fresh. Delete Account needs no grant for an account without a method (§8): the CLI's
  `forget` uses it.
- **Logged:** each try with the kind `agent_sign_in` and its outcome; the account id only on a
  sign-in. Never the secret, the device or the address.
- **Reaching the owner:** its first message is an ordinary DM request; the owner's Accept is
  the only friendship. Plain Team never befriends or greets it (not at its first identity, not by
  backfill: both skip the handle `plain.dev`).

## 5. Passkeys (WebAuthn Level 3, platform authenticators)

**Phase 2 (owner, 2026-12-05).** Continue with Apple is the only way in for now: the server and
the engine keep this section's endpoints and calls, and no screen uses them (no Use a Passkey,
no passkey reauthentication).

### 5.1 The app's requests

- `ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: <RP id>)`.
- **"Use a Passkey"** first makes an assertion request with an empty `allowedCredentials` and
  `userVerificationPreference = .required`, performed with `.preferImmediatelyAvailableCredentials`.
  iOS answers `.canceled` both when no passkey is on the device and when the user dismisses the
  sheet, so the app never registers on that error alone. It shows one confirmation dialog: "No
  passkey was used." with **Create Passkey**, **Use Another Device** (the same
  assertion without the option, so the system sheet offers a phone or tablet nearby) and Cancel.
  Only Create Passkey goes to registration (§5.3), which first asks for the invite code when the
  gate is on. Cancel returns to where the user was. "Use a Passkey" stays sign-in and sign-up in
  one button, as the UX plan says; the dialog is the one step this adds (UX lane, §2).
- Registration: `createCredentialRegistrationRequest(challenge:name:userID:)` with the
  server's `user_id`, name `Plain`, `attestationPreference = .none`,
  `userVerificationPreference = .required`.
- After the handle is set, the app calls `ASCredentialUpdater().reportPublicKeyCredentialUpdate(
  relyingPartyIdentifier:userHandle:newName:)` with `@handle`, so the Passwords app shows the
  handle instead of `Plain`. On a handle change, again. Failure is ignored.
- `passkey_unknown` means only "no such credential id is stored". On it, and after Delete Account
  for each of the account's credentials, the app calls `reportUnknownPublicKeyCredential(
  relyingPartyIdentifier:credentialID:)`, so the dead passkey leaves the user's Keychain (iOS 26
  API, present in the iOS 27.2 SDK). No other error triggers it.
- **Interrupted registration.** The authenticator stores the passkey before the server sees it.
  Before sending register finish, the app writes a pending record (RP id, credential id, time) to
  its own Keychain. On a 2xx, or `passkey_exists` (the server has it), it deletes the record
  without reporting. It reports the credential unknown only on a definitive refusal of the
  registration itself: `passkey_challenge`, `passkey_malformed`, `passkey_rp`, `passkey_flags`,
  `passkey_key`, `passkey_origin`, `invite_invalid`, `invite_required`, `account_banned`. On a
  network failure, a 5xx, `rate_limited` or a cancelled sheet it keeps the record. A kept record
  is resolved only by an authoritative answer: a later sign-in with that credential that succeeds
  (clear) or answers `passkey_unknown` (report, then clear). A record never resolved is deleted
  after 30 days without reporting; a stray passkey is better than a destroyed one. Test P11.
- No security-key provider and no AutoFill-assisted request in phase 1.

### 5.2 Challenges

- Each begin call creates one challenge: 32 random bytes, returned base64url, with an opaque
  `challenge_id` (16 random bytes, base64url). The server stores the id, SHA-256 of the
  challenge, `kind` (`passkey_get` or `passkey_create`), purpose, the session id when the
  purpose needs one, the WebAuthn user id for `passkey_create`, a reserved invite (§6.3), and
  `expires_at` = now + 5 minutes.
- Finish claims the challenge by id with `DELETE ... WHERE id = $1 AND kind = $2 AND
  expires_at > now() RETURNING ...` in its own committed transaction (§6.6), then compares
  SHA-256 of the challenge in `clientDataJSON` with the stored hash using
  `subtle.ConstantTimeCompare`. A challenge is spent by its first finish, pass or fail. Tests P1, P2.
- Purpose, session id, user id and invite reservation come from the claimed row only. Finish
  bodies carry no purpose. A challenge stored with a session id (`reauth`, `link`) MUST be
  finished with that same live session; any other session or none is `passkey_challenge`. Test P12.
- At most 20 unconsumed challenges per source address; the 21st begin evicts that address's
  oldest. Expired rows are deleted by a job every 10 minutes.
- iOS requests take no timeout. A sheet left open past 5 minutes fails at finish with
  `passkey_challenge`, and the app starts over once, silently.

### 5.3 Registration (sign-up and link)

`POST /v1/auth/passkey/register/begin` with purpose `sign_up` (no session, invite code when the
gate is on) or `link` (session with a fresh re-authentication, §5.5). It returns the challenge,
the RP id, a `user_id` and `exclude_credentials`.

- `user_id` (the WebAuthn user handle) is 16 random bytes. For `sign_up` it is new and becomes
  the account's `webauthn_user_id`. For `link` it is the account's existing one, and
  `exclude_credentials` lists the account's credential ids.
- `sign_up` with the gate on validates and reserves the invite before any passkey exists (§6.3).

`POST /v1/auth/passkey/register/finish` with `challenge_id`, `credential_id`,
`client_data_json`, `attestation_object`. The server MUST refuse unless all of these hold:

| # | Check | Error |
|---|---|---|
| 1 | Sizes: `client_data_json` ≤ 2048 bytes, `attestation_object` ≤ 4096, `credential_id` 1 to 1023 bytes | `passkey_malformed` |
| 2 | The challenge is claimed (§5.2) with kind `passkey_create`, and the session rule holds | `passkey_challenge` |
| 3 | `clientDataJSON` decodes as a JSON object; `type` is `webauthn.create`; `challenge` is base64url without padding and decodes to the stored challenge | `passkey_challenge` |
| 4 | `origin` is exactly the environment's app origin (§3). `crossOrigin` is absent or `false`. `topOrigin` is absent | `passkey_origin` |
| 5 | `attestation_object` is a CBOR map (§5.7) with text keys `fmt` (text), `attStmt` (map), `authData` (bytes) | `passkey_malformed` |
| 6 | `authData` parses (§5.8): its RP id hash equals SHA-256 of the RP id | `passkey_rp` |
| 7 | Flags: UP (bit 0) and UV (bit 2) set; AT (bit 6) set; BS (bit 4) set only if BE (bit 3) is set | `passkey_flags` |
| 8 | The attested credential id equals `credential_id` | `passkey_malformed` |
| 9 | The credential public key is an ES256 COSE key (§5.9) on P-256 | `passkey_key` |
| 10 | `credential_id` is not stored for any account (unique index) | `passkey_exists` |
| 11 | Sign-up and link: the tombstone check (§6.3) | `account_banned` |

- **Attestation.** Plain requests `none` and derives no trust from attestation. `fmt` `none`
  with an empty `attStmt` is the expected case. Any other `fmt` is accepted, its `attStmt`
  ignored, and the `fmt` value logged. Refusing it would lock out a password manager that
  ignores the preference, and verifying it would buy nothing Plain uses.
- **Sign count.** The authData counter is stored as is; 0 is normal for synced passkeys.
- Stored per credential: id, account id, the COSE key bytes, the counter, BE, BS, `fmt`,
  `created_at`, `last_used_at`. At most 10 passkeys per account (`passkey_limit`).
- Sign-up then creates the account (§6.2) in the account transaction (§6.6) and returns a session (§7).

### 5.4 Sign-in and re-authentication

`POST /v1/auth/passkey/sign-in/begin` with purpose `sign_in` (no session) or `reauth` (session;
the response lists the account's credential ids as `allow_credentials`, and the app passes them
as `allowedCredentials`).

`POST /v1/auth/passkey/sign-in/finish` with `challenge_id`, `credential_id`,
`client_data_json`, `authenticator_data`, `signature`, `user_handle`. Checks, in order:

| # | Check | Error |
|---|---|---|
| 1 | Sizes: `client_data_json` ≤ 2048, `authenticator_data` 37 to 1024, `signature` 8 to 72, `credential_id` 1 to 1023 | `passkey_malformed` |
| 2 | The challenge is claimed with kind `passkey_get`, and the session rule holds | `passkey_challenge` |
| 3 | `clientDataJSON`: `type` is `webauthn.get`; the challenge matches | `passkey_challenge` |
| 4 | Origin rules as registration check 4 | `passkey_origin` |
| 5 | The credential id is stored | `passkey_unknown` |
| 6 | For `sign_in`: `user_handle` is present and equals the credential's account's `webauthn_user_id`. For `reauth` and `ops`: the credential belongs to the session's account (for `ops`, a moderator's), and `user_handle`, which WebAuthn lets be empty when credentials were listed, is checked only when present | `passkey_mismatch` |
| 6a | `authenticator_data` parses; RP id hash matches; UP and UV set; AT clear; BS set only if BE is set; BE equals the stored BE | `passkey_rp` / `passkey_flags` |
| 7 | The signature verifies: `ecdsa.VerifyASN1(key, SHA-256(authenticator_data ‖ SHA-256(client_data_json)), signature)` after the strict DER parse of §5.8 | `passkey_signature` |
| 8 | Counter, atomically: `UPDATE passkeys SET sign_count = $new WHERE id = $1 AND ($new > sign_count OR ($new = 0 AND sign_count = 0)) RETURNING id`. No row: refuse | `passkey_counter` |

- On success: store BS, `last_used_at`, and the counter; then `sign_in` returns a session (§7)
  and `reauth` marks the session re-authenticated (§5.5).
- Refusing a counter that did not grow is Plain's policy, not proof of cloning: two assertions
  can arrive out of order. The app retries once with a fresh challenge (which yields a higher
  counter); a second refusal is shown as "Couldn't sign in." and logged.
  Synced passkeys always report 0, so this only touches authenticators that count. Test P6.
- A banned account signs in normally; its session is restricted (§7.3).
- Failures count toward the per-credential limit (§11).

### 5.5 Re-authentication and linking a second method

Linking a sign-in method, removing one, and deleting the account each need a fresh
re-authentication with a method the account already has.

- A successful Apple `reauth` (sub equals the account's Apple identity) or passkey `reauth`
  sets `sessions.reauth_at = now()` and `sessions.reauth_version` = the account's current
  `auth_version` on the session that asked, under the account lock, after rechecking there that
  the method used still belongs to the account.
- **A sign-in is itself a fresh proof** (review B3, 2026-12-05): every new session is created
  with `reauth_at = now()` and the account's `auth_version`, so for its first 5 minutes it holds
  one grant like a reauth's. A new phone that must set Messages up again (protocol §6 "Asking
  first"), or a Delete Account right after signing in, needs no second sign-in. After 5 minutes,
  or once spent, the guarded action answers `reauth_required` and the app runs the method's
  reauth, then retries. Test R1 advances the clock past the sign-in's grant.
- A guarded action consumes it in its transaction: `UPDATE sessions SET reauth_at = NULL WHERE
  id = $1 AND reauth_at > now() - interval '5 minutes' AND reauth_version = (SELECT auth_version
  FROM accounts WHERE id = $2) RETURNING id`. No row: `reauth_required`. So a grant earned with a
  method that was removed (or any other `auth_version` change) is dead
  (403). One re-authentication allows one guarded action. Test R1, R2.
- **Link Apple:** nonce purpose `link`, then `POST /v1/auth/apple` with purpose `link`. The
  token passes §4.3; its `sub` MUST NOT belong to any account (`identity_in_use`, 409); the
  account MUST NOT already have an Apple identity (`apple_already_linked`, 409); the code
  exchange MUST succeed (§4.5).
- **Link a passkey:** register begin with purpose `link` consumes the re-authentication and
  stores the account's `auth_version` with the challenge. Finish, under the account lock, adds the
  credential only if the session is the one that asked and is live, and `auth_version` is
  unchanged (`reauth_required` otherwise).
- **`auth_version`** is an integer on the account, incremented in the transaction of every
  method removal, Apple `consent-revoked` or `account-delete`, and ban. A link Apple request
  checks it too: the `link` nonce stores it at issue.
- **Remove a method:** `DELETE /v1/auth/methods/apple` or `DELETE
  /v1/auth/methods/passkeys/{credential_id}`, guarded, under the account lock (§6.6). The last
  method MUST NOT be removed (`last_method`, 409). After the grant is consumed and that check,
  and before the method row is deleted, the transaction writes the deletion-list object
  `removed/<account_id>/<tag hex>.json` (operations 6), `tag` being the method's §6.3 tag, with
  a 3-second timeout; without a 2xx answer it rolls back and answers `unavailable` (503), the
  grant unspent. A restore deletes every method that has such an object (operations 7.4), so a
  method removed because it leaked does not come back. Removing Apple queues its refresh token
  for revocation (§4.5). Removing a method also revokes every session created by that method (§7.5)
  except the session that removed it, so a method removed because it leaked takes its sessions
  with it. Test R3.
- Link Apple and link passkey also run the tombstone check (§6.3). Test I2.
- An account with zero methods (only reachable through §4.6) cannot re-authenticate; for it,
  Delete Account is not guarded (§8).
- Accounts are never merged. Signing up with a passkey while an Apple account exists makes a
  second account; the invite gate makes this rare in the alpha, and the Passport shows its
  sign-in methods so the user can see which account they are in.

### 5.6 The review page's passkey

Not built in phase 1. There is no review page and no `/ops/` route: the owner reviews with the
`plain-server` command inside the service container (`server/internal/ops`), which is not
reachable over HTTP (moderation §1, §14). The rules below are the spec for when the page is
built, before the first public build.

The moderation spec's review page signs in with a passkey on origin
`https://api.plainbrowser.com` (prod only; `dev` uses `https://api.dev.plainbrowser.com` and its
own RP id). Origins come from configuration (§3), never constants.

- Routes `POST /ops/auth/begin` and `POST /ops/auth/finish`, served only to the browser page,
  never under `/v1`. Begin sets a pre-login cookie (`plain_ops_pre`, 32 random bytes,
  `Secure`, `HttpOnly`, `SameSite=Strict`, `Path=/ops/`, no `Domain`, 5 minutes) and stores its hash with the `ops`
  challenge. Finish MUST present the same cookie, so a page elsewhere cannot log a moderator into
  an attacker's account (login CSRF). Finish requires `Origin: https://api.plainbrowser.com`.
- Finish runs the full §5.4 verifier with origin `https://api.plainbrowser.com` and purpose
  `ops`, then requires the `moderator` role and an account that is not banned. App origins are
  never accepted for `ops`, and the `ops` origin never for app purposes.
- The ops session is a cookie (`plain_ops`, 32 random bytes, stored hashed, `Secure`,
  `HttpOnly`, `SameSite=Strict`, `Path=/ops/`, no `Domain`): 12 hours absolute, 30 minutes idle.
  No `__Host-` prefix, because that prefix requires `Path=/` and moderation scopes the cookie to
  `/ops/`; the API host serves nothing else that sets cookies, and `/v1` ignores cookies. Every
  request rechecks the session, the role and the account. Removing the role, a ban, Delete
  Account and removing the passkey used delete the ops sessions in the same transaction.
- Limits: the sign-in rows of §11. CSRF tokens and page headers are moderation's.
- **What moderation must allow** (§2): WebAuthn needs script and fetch, so the sign-in page
  alone sends `Content-Security-Policy: default-src 'none'; script-src 'self'; connect-src 'self';
  style-src 'self'; form-action 'self'; frame-ancestors 'none'` and loads one static file,
  `/ops/login.js` (begin, `navigator.credentials.get`, finish). Every other review page keeps
  moderation's policy. The ceremony runs in the auth code with the auth database pool
  (challenges, counters, account and ban state, `ops_sessions`), not under moderation's narrower
  `ops_auth` role. Per request, `ops_auth` calls one `SECURITY DEFINER` function,
  `ops_session_check(token_hash)`, granted to it alone: it returns the moderator's account id only
  if the session is live, the `moderators` row exists and the account is not banned, and it
  updates the idle timestamp. `ops_auth` needs no other grant for this. The `moderator` role has one source: moderation's `moderators` table; the account
  record has no role field.
- Test P10, run under the real CSP header and database roles.

### 5.7 CBOR subset

The server decodes CBOR (RFC 8949) with a small decoder of its own; the standard library has
none. It accepts only:

- Major types 0 (unsigned), 1 (negative), 2 (bytes), 3 (UTF-8 text, validated), 4 (array), 5
  (map), and in type 7 only `false`, `true`, `null`. Arrays may appear only inside values Plain
  ignores (`attStmt`, extensions).
- Definite lengths only. Indefinite lengths, tags (type 6), floats, `undefined` and reserved
  additional-info values 28 to 30 are refused.
- WebAuthn asks authenticators for CTAP2 canonical CBOR. The server deliberately does not
  require it (it gains nothing from canonical form and some providers may not emit it), and it
  never re-encodes what it stores. A declared length past the end of the input is refused before
  anything is allocated.
- `attestationObject` and the COSE key must be consumed exactly: no trailing bytes.
- Nesting depth at most 4. At most 16 entries per map. Duplicate map keys refused.
- Map keys in `attestationObject` are text; in COSE keys integers.
- Decoding returns how many bytes it read, so authData parsing knows where the COSE key ends.

Every refusal is `passkey_malformed`. Fuzzed in test C3.

### 5.8 Authenticator data and signature bytes

`authenticatorData`:

| Offset | Length | Field |
|---|---|---|
| 0 | 32 | RP id hash |
| 32 | 1 | Flags: UP 0x01, UV 0x04, BE 0x08, BS 0x10, AT 0x40, ED 0x80. Bits 0x02 and 0x20 are reserved and ignored |
| 33 | 4 | Sign count, big-endian unsigned |
| 37 | 16 | AAGUID (only when AT). Not checked; all-zero is normal |
| 53 | 2 | Credential id length L, big-endian, 1 to 1023 (only when AT) |
| 55 | L | Credential id (only when AT) |
| 55 + L | n | Credential public key, one CBOR map (only when AT) |
| … | m | Extensions, one CBOR map (only when ED). Parsed for shape, ignored |

After the last present part no byte may remain (`passkey_malformed`).

**Signatures.** WebAuthn ES256 signatures are DER `Ecdsa-Sig-Value` (SEQUENCE of two INTEGERs).
Before `ecdsa.VerifyASN1` the server parses strictly: one SEQUENCE with a short-form length
covering the rest exactly; two positive INTEGERs, minimally encoded, each 1 to 33 bytes, each
in [1, n−1]; nothing after. High-S signatures are valid (WebAuthn does not normalise S).

**DER to raw.** The Apple client secret (§4.5) is a JWS, which needs `r‖s` as two 32-byte
big-endian values. Conversion: parse as above, strip a leading `0x00`, left-pad each to 32
bytes, concatenate. A value longer than 32 bytes after stripping is an error. Vector V7.

### 5.9 COSE key

A credential public key MUST be a CBOR map that holds these labels with these values. Other
integer labels are ignored; text labels are refused:

| Label | Name | Value |
|---|---|---|
| 1 | kty | 2 (EC2) |
| 3 | alg | −7 (ES256) |
| −1 | crv | 1 (P-256) |
| −2 | x | 32 bytes |
| −3 | y | 32 bytes |

The point `0x04 ‖ x ‖ y` MUST parse with `ecdsa.ParseUncompressedPublicKey(elliptic.P256(),
…)`, which refuses points off the curve and the point at infinity (`passkey_key`). The server
stores the COSE bytes exactly as received. No other algorithm is accepted in phase 1; Apple
passkeys and the common password managers use ES256.

## 6. Accounts and handles

### 6.1 Account record

| Field | Rule |
|---|---|
| `id` | UUIDv4 from `crypto/rand`. Never derived from a sign-in method. The protocol's "account" |
| `member_number` | From a Postgres sequence at creation, starting at 1 in each environment. Never reused, including after deletion. Shown as at least 6 digits, zero-padded ("No. 004213") |
| `created_at` | Shown as "Member since December 2026" |
| `state` | `pending_handle` until a handle is set, then `active`. Bans live in moderation's columns |
| `handle` | Null while `pending_handle` |
| `webauthn_user_id` | 16 random bytes, unique, never shown |
| `invited_by` | The inviting account id, or null (owner-minted or gate off). Set to null when the inviter is deleted |
| `handle_changed_at` | Time of the last handle change |

No email, phone, name, birthday or Apple data beyond `sub` and the refresh token.

### 6.2 Creating an account

An account is created only by `POST /v1/auth/signup` (Apple) or passkey registration finish
with purpose `sign_up`. In one transaction:

1. Check `max_accounts` and the gate (§6.3). Consume the invite. The cap counts accounts with a
   handle (M20, 2026-12-05): under the counter row's lock, which still serializes creations,
   creation counts `state = 'active'` accounts. An account that stops at the handle step holds
   no place, so a run of such sign-ups cannot fill the cap. Setting a handle is never refused
   for the cap, so it can be passed by at most the accounts waiting at the handle step (bounded
   by §11's 500 creations a day). `/readyz` shows `accounts_cap` from 90 % of `max_accounts`.
2. Check the tombstones (§6.3).
3. Insert the account (`pending_handle`), the Apple identity or the passkey credential.
4. Insert the session (unbound, §7.2).

A unique violation on the Apple `sub` (two first sign-ins racing) rolls back and retries once
as a sign-in to the account that won, so both devices end in the same account. Test A9.

An account still in `pending_handle` 30 days after creation is deleted by the §8 path (its
invite stays consumed). Signing in to it before then resumes the handle step (UX plan).

### 6.3 The invite gate and tombstones

**Open sign-up (owner, 2026-12-05; decisions, "Messages: Apple only, open sign-up").** The gate
is off in every environment (migration `0012`), so an unknown Apple `sub` creates its account at
once and the app has no invite step. The mechanics below stay for a gate the owner turns back
on; only the account cap answers `invite_required` while it is off.

The gate's numbers are moderation's (§2). The mechanics here:

- **Normalising a code:** remove spaces and `-`; uppercase ASCII; map `I` and `L` to `1`, `O`
  to `0`; refuse `U` and any character outside Crockford's alphabet
  `0123456789ABCDEFGHJKMNPQRSTVWXYZ`; refuse a length other than 12. The stored value is
  SHA-256 of the 12 normalised ASCII bytes. Vector V8.
- **Apple path.** `POST /v1/auth/apple` with purpose `sign_in` and an unknown `sub` does not
  exchange the code. If the gate is off, it creates the account at once (§6.2, with the
  exchange). If the gate is on, it answers `invite_required` (403) with a `signup_ticket`: 32
  random bytes, base64url, stored hashed, single use, holding the verified `aud`, `sub`, `iat`,
  the token's `nonce` value (for §4.5's response check) and the authorization code, valid until the earlier of 4 minutes from now and the identity token's
  `iat` + 5 minutes (the code's life). A ticket that is unknown, used or past that time answers
  `apple_expired` (401), like the token it stands for. The app shows the invite field;
  `POST /v1/auth/signup` with the ticket and the code consumes the ticket, checks the invite,
  exchanges the Apple code and creates the account. A ticket that expires is deleted with its
  code; the user starts again with the Apple sheet. One Apple sheet covers the normal case.
- **Passkey path.** `register/begin` with purpose `sign_up` asks `invite_required` before
  returning a challenge when the gate is on and no code is given. A valid code is reserved for
  that challenge for 5 minutes (`invites.reserved_until`, `reserved_challenge`), so a parallel
  redemption cannot take it between begin and finish. A code that is reserved by another live
  challenge answers `invite_invalid`.
- **Redemption at commit.** The reservation does not freeze anything else. The account
  transaction takes the locks of §6.6 in order (counter, settings, inviter, invite) and rechecks:
  the count is under `max_accounts`, the gate and away switch, the inviter exists and is not on
  hold, and the invite is reserved by this challenge (or, on the Apple path, unreserved), not
  used, not expired, not revoked. Any failure rolls back with `invite_invalid` or
  `invite_required` (cap, away). Test I3.
- **Attempt accounting.** Moderation's numbers apply: 5 failed codes an hour per account in
  sign-up, 20 an hour per source address, and after 500 failures in a day every redeem attempt is
  delayed 2 s until the day ends. Here, the "account in sign-up" is the Apple `sub` held by the
  ticket (tickets are single use, so the `sub` is the identity), and on the passkey path, where no
  identity exists before the passkey, only the address applies. Failures are counted in their own
  committed transaction (§6.6), so a rollback never erases them; passkey begin counts before any
  challenge exists.
- **Links.** A friend's invite arrives as `https://plainbrowser.com/join#<code>` (Plain
  recognises it when it loads it) or `plainbrowser://join#<code>` from the web page (the code
  stays in the fragment, which no log sees; `POST /v1/invites` mints this form since
  2026-12-08). Plain keeps
  the code in memory as a pending intent (UX plan) and fills the invite field. It is never
  redeemed without the user's tap.
- **Redeeming** follows moderation's attempt limits; a wrong code answers `invite_invalid`,
  never saying whether the code existed, expired or was used.
- **Tombstones.** Before creating an account and before linking a method, the server computes
  the tag and refuses a match with `account_banned`. Exact bytes, shared with moderation (which
  writes them; §2):
  - Apple: HMAC-SHA256(`TOMBSTONE_KEY`, `"plain-tombstone-v1\x00apple\x00" ‖ sub` as UTF-8).
  - Passkey: HMAC-SHA256(`TOMBSTONE_KEY`, `"plain-tombstone-v1\x00passkey\x00" ‖ credential id`
    raw bytes).
  - `TOMBSTONE_KEY` is 32 bytes from an environment variable, separate per environment. Vector V10.
  - Accepted limit: a banned person can make a new passkey, which has a new credential id and no
    tombstone. The invite gate, moderation's inviter linkage and the Apple tag are the real
    barriers; the passkey tag only stops reuse of the same passkey.

### 6.4 Handle rules

The server lowercases ASCII letters first. Any byte outside ASCII fails rule 2. Then:

| # | Rule | Reason code |
|---|---|---|
| 1 | Length 3 to 20 | `length` |
| 2 | Only `a`–`z`, `0`–`9`, `.`, `_` | `characters` |
| 3 | Starts with a letter or digit; does not end with `.`; no `..` | `dots` |
| 4 | Not only digits (member numbers are digits) | `digits` |
| 5 | Domain-like: contains a `.` and the text after the last `.` is a top-level domain in the embedded IANA list | `reserved` |
| 6 | Plain-like: after removing `.` and `_` and mapping `0→o 1→l 3→e 4→a 5→s 7→t`, starts with `plain`, or contains `plainbrowser`, or the handle ends with `.plain` or `_plain` | `reserved` |
| 7 | In the reserved list below | `reserved` |
| 7a | No word of the Site Comments word list, by its whole-word rule (`.` and `_` end a word; spaced letters and plurals count), checked on the handle and on the handle without its trailing digits (App Review 1.2, audit A6, 2026-12-20) | `reserved` |
| 8 | Not held by another account (active, or released less than 30 days ago, §6.5) | `taken` |

Reserved list (compared after the rule-6 mapping too): `about`, `abuse`, `account`,
`accounts`, `add`, `admin`, `administrator`, `api`, `app`, `apple`, `apps`, `blog`, `contact`,
`dev`, `everyone`, `help`, `here`, `icloud`, `info`, `invite`, `join`, `legal`, `login`, `mail`,
`me`, `messages`, `mod`, `moderator`, `news`, `null`, `official`, `passport`, `postmaster`,
`privacy`, `root`, `security`, `settings`, `signin`, `signup`, `staff`, `status`, `support`,
`system`, `team`, `terms`, `test`, `undefined`, `www`, `you`.

- The TLD list is IANA's `tlds-alpha-by-domain.txt`, lowercased, embedded in the server with
  `//go:embed`, and refreshed by hand with each server release. A TLD added later does not
  affect existing handles.
- Rule 6 is narrow on purpose: `explain` and `theplain` pass. `plainly` is refused by the
  prefix test, an accepted cost. The owner can assign a reserved handle with a server command.
- The app validates rules 1 to 4 as the user types and asks the server for the rest.
- Rule 7a gives no reason of its own: the answer is the reserved list's, so the app says
  "unavailable" and nothing tells which word. Handles held before 2026-12-20 are not checked
  again.
- The server is the authority. Uniqueness is a unique index on `handle` over accounts and held
  handles together (one `handles` table, §12).

### 6.5 Setting and changing a handle

- `POST /v1/account/handle/check` answers `available`, or `unavailable` with the reason code.
  `taken` and `reserved` are both reported as `unavailable` with reason `taken` or `reserved`
  (the difference leaks nothing useful).
- `PUT /v1/account/handle` sets it. In `pending_handle` it activates the account. Otherwise it is
  a change:
  - At most one change per 7 days (`handle_change_too_soon`, 409, with `retry_after_s`).
  - The old handle is held for the same account for 30 days: nobody else can take it, and the
    account may take it back. After 30 days it is free.
  - Friends are not told by auth. Contacts are pinned by account key and account id, not by
    handle (protocol), so a change never changes trust.
  - Old `plainbrowser.com/@old` links stop resolving at once. A redirect would tell anyone who
    the old handle became.
- A race for one handle is settled by the unique index; the loser gets `handle_taken` (409).
- A deleted account's handle is held 30 days with no account link, then freed. A banned
  account's handle is held for good (moderation).

### 6.6 Transactions, claims and locks

- **Claims commit alone.** Nonces, challenges and signup tickets are claimed (deleted) in a short
  transaction committed before any verification. Failure counters (§11) are written in their own
  committed transaction. Account changes run in a separate transaction afterwards. A rollback of
  that transaction therefore never restores a spent claim or erases a counted failure.
- **One lock per account.** Every auth action that changes an account's methods, sessions,
  handle, invites or existence starts its transaction with `SELECT ... FROM accounts
  WHERE id = $1 FOR UPDATE`, before touching any other row of that account.
- **Global lock order**, for every transaction in auth and moderation that takes more than one:
  1. the one-row account counter (moderation's `max_accounts` counter, `FOR UPDATE`);
  2. the one-row service settings (`invite_gate`, away switch; `FOR SHARE` to read, `FOR UPDATE`
     to change);
  3. account rows, in ascending id order (the inviter is one of them);
  4. invite rows.
  Account creation takes 1, 2, the inviter (3) and the invite (4), then inserts. Delete Account
  takes 1 (it decrements the count), then its account, then its invites. Moderation's hold,
  away and mint actions take the same order. Account creation has no row of its own yet and also
  relies on the unique indexes (Apple `sub`, credential id, handle). Test I3.
- So these invariants hold under concurrency, each with a race test: at least one method remains
  (R3); at most 10 passkeys, 1 Apple identity and 10 sessions (S2); one handle change per 7 days
  (H2); deletion sees no session created after it (D2); a link finish after a deletion or method
  removal finds no account or a changed `auth_version` (R2).
- Inside the locked transaction a guarded action rechecks that its session is still live.

## 7. Sessions

### 7.1 Tokens

- A session token is 32 bytes from `crypto/rand`, sent as `Authorization: Bearer
  <base64url, 43 characters>`.
- The server stores SHA-256 of the 32 decoded bytes, never the token. Lookup is by that hash
  (unique index). No salt: the token has 256 bits of entropy. Vector V3.
- The token is never logged, never put in a URL, and never sent to any host but the API host.
- In the app it is one Keychain item in the shared access group,
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, written and read only by the allowlisted
  Keychain file (plan §8). The app, the Share extension and the Notification Service Extension
  use the same token.

### 7.2 States and binding

| State | Created by | Lifetime | May call |
|---|---|---|---|
| Unbound | Any sign-in or sign-up | 24 hours from creation, not sliding | Account, handle, methods, sign-out, delete, the protocol's identity and device-enrollment endpoints, reads of its own account's device list and history (wire §3), and its own joins (wire §4D: register, cancel, read the answer, `can_join`) |
| Bound | The protocol's device enrollment | 90 days sliding (§7.3) | Everything its account state allows |

- Any other endpoint answers `device_required` (403) for an unbound session, and
  `handle_required` (403) for an account in `pending_handle`.
- Binding is `UPDATE sessions SET device_id = $2 WHERE id = $1 AND device_id IS NULL`; zero rows
  means the session is already bound (`session_bound`, 409). One session per device; a device
  has at most one session. Two wire operations move a bound session to a new device id in their
  own transaction, ending the old device: account-key replacement, and an enrollment whose list
  removes the session's own device (wire §3).
- At most 10 sessions per account. Creating the 11th deletes the least recently used unbound
  session; if all 10 are bound (more than the 5-device limit allows, so only after a bug), it
  answers `session_limit` (409).

### 7.3 Expiry and use

- A request is authenticated by one query: the session by hash, joined to its account, with
  `expires_at > now()`. No row answers `session_invalid` (401). No in-memory cache: a revocation
  takes effect on the next request.
- **Banned accounts.** A ban does not delete sessions; it restricts them, so the server can still
  say `account_banned` and the user can still leave. For an account with `banned_at` set, only
  these answer normally: `GET /v1/account`, moderation's `GET /v1/account/status`, the `reauth`
  ceremonies, `POST /v1/account/delete` and `POST /v1/auth/sign-out`. Every other endpoint answers
  `account_banned` (403). Sign-in to a banned account succeeds with the same restriction. "Sessions
  revoked" in moderation's ban means this, plus the device routing moderation describes. Test B1.
- Sliding expiry: when `last_seen_at` is more than 24 hours old, the request also runs `UPDATE
  sessions SET last_seen_at = now(), expires_at = now() + interval '90 days' WHERE id = $1`. So a
  bound session expires between 89 and 90 days after its last use. No absolute maximum.
- **Open event streams.** Revoking a session sends `NOTIFY session_revoked, '<session id>'` in
  the revoking transaction. A process holding a stream for that session closes it on receipt.
  Because a notification can be lost, each stream also rechecks its session against Postgres
  every 30 s (with its queue re-read, plan §8) and closes at the session's `expires_at`; and a
  process whose `LISTEN` connection drops closes every stream it holds before reconnecting. The
  bound: a revoked session's stream closes within 30 s, usually within 1 s. Test S3.
- On `session_invalid` the app deletes the token only if it is still the token that request
  used (§7.6), and never while storage's `session` file says signed out: a Sign Out or Delete
  Account in progress owns the token until its last step (storage S11.6). Otherwise it
  shows "Sign in again to get messages." (UX plan). The extensions fail closed:
  the Share extension offers only Read Later and Add to Favorites, the Notification Service
  Extension shows "New message".

### 7.4 Sign-out

`POST /v1/auth/sign-out` with the session. In one transaction: delete the session; if it was
bound, mark its device signed out (wire §4). Answers 204,
also when the session was already gone (the app is signing out either way). The app's order is
storage S11.6: local data first, then this call, then the token. Only a 2xx or a 401 confirms
it; a 426 (this build is too old) keeps the token pending until an updated build signs out.

### 7.5 Revocation summary

| Event | Sessions revoked |
|---|---|
| Sign-out | That session |
| Device removed from the account's device list (protocol) | The device's session |
| Delete Account | All of the account's |
| Ban (moderation) | None deleted; all restricted (§7.3) |
| Apple `consent-revoked` or `account-delete` | Every session with `auth_method` = `apple` |
| A sign-in method removed (§5.5) | Every session created by that method, except the remover's |

| Unbound for 24 hours, or bound and idle for 90 days | That session (expired rows are deleted by the hourly `expire_auth` job, operations 5.4) |
| A database restore (operations 7.4) | All, of every account |

Each session stores `auth_method`: `apple`, or `passkey:<credential row id>`, the method that
created it. A re-authentication does not change it.

**A session's end is its device's end.** Whenever a bound session is deleted by any row above
except the device-list removal (which already ended the device), the same transaction marks its
device signed out (wire §4). The device id never binds again: the phone signs in, gets an unbound
session and enrolls as a new device, replacing its old entry in the same signed list (protocol §5
"Returning"). Test S4.

### 7.6 One token across three processes

The app, the Share extension and the Notification Service Extension share one Keychain token.

- Every write or delete of the token item happens while holding an exclusive `flock` on
  `auth.lock` in the App Group container, and is compare-and-swap: read the item, check it is
  still the token (or the absence) the caller started from, then write or delete. A stale
  `session_invalid` therefore never deletes a newer token. Readers take no lock.
- The token item's attributes carry the account id and, once the session is bound, its device
  id, written under the same lock when enrollment or a rebind answers. The trust snapshot
  (protocol §14) carries both too; an extension that finds either missing or different fails
  closed.
- Only the app and the Share extension ever write it. The extension signs in only when no token
  exists (§12), under the same lock, and gives up if a token appeared meanwhile.
- Test K1 (Swift, two processes simulated by two clients over one lock file).

### 7.7 Why a session ended (review B3, M12, M14; 2026-12-05)

A phone whose session ended because of another device or a deletion learns why on its next call,
instead of a bare "Sign in again".

- When a device-list change removes devices (protocol §5, §6) or Delete Account deletes the
  account (§8), the token hash of each session it ends is kept in `ended_sessions` with a
  reason: `device_replaced` (the account key was replaced, `POST /v1/account/identity/replace`),
  `device_removed` (any other list change that drops the device), `account_deleted`.
- A request whose token no session holds answers 401 `session_invalid` as always, plus
  `"reason"` when the token is in `ended_sessions`. Older apps ignore the member.
- The app: `account_deleted` erases everything Messages holds for the account on that phone,
  the account key included, and the signed-out Passport says "Your account was deleted from
  another device." `device_replaced` and `device_removed` keep the phone's data and show the
  reason on "Sign in again".
- Rows hold only the token hash and live as long as a session can (90 days); the daily
  `expire_ended_sessions` job deletes older ones. Plain session expiry and Sign Out record no
  reason. Test `TestReplaceAfterSignInAndTheReason`, `TestRemovedAndDeletedReasons`.
- **A deletion reaches a phone at "Sign in again" (review N15, 2026-12-06).** A row that a
  device-list change wrote (`device_replaced`, `device_removed`) also keeps the account's id
  (migration 0022). Delete Account turns every such row of the account into `account_deleted`,
  restarts its 90 days at the deletion, and clears the id, so no row links a token to a deleted
  account. A trigger on the account row's delete does the same for a deletion the previous build
  makes during the deploy overlap. The phone keeps that ended token in the Keychain (`ended-session`, app group only) as
  its check credential: it authorizes nothing, because no session holds it. At each start of
  Plain it calls `GET /v1/account/status` with it. `account_deleted` erases everything, as on a
  phone still signed in. A plain `session_invalid` (the row expired) drops the credential.
  Signing in again or erasing drops it too. Limit: a phone that was signed out by another phone
  more than 90 days before the deletion is not reached (its row is gone). Test
  `TestDeletionReachesAnEndedPhone`; Swift `deletionReachesAPhoneThatShowsSignInAgain`.

### 7.8 One more Start Fresh (owner, 2026-12-10)

Start Fresh is limited to 3 in 24 hours per account (§7.7, api `identity/replace`). The owner's
rule: "Owner always gets one more." After 3, one more is allowed from a phone that was the
account's before the first of them, and someone who has only the email inbox must not qualify.

- **A run.** Start Freshes each less than 24 hours after the one before are one run. Its first
  is where a takeover begins. A run ends only after a quiet day, so its first stays the anchor
  however long the window rolls. (Anchoring to the oldest in the 24 hours would fail: once the
  first ages out, the owner's own Start Fresh becomes the oldest, and the intruder's phone it
  ended would qualify.)
- **The proof.** A token of a session that had Messages set up (bound to a device: only the
  account key's holder binds one) and that the run's first Start Fresh ended. The server holds
  it already: `ended_sessions` keeps each ended token's hash with `ended_at`, the same clock
  value as the Start Fresh's `retired_account_keys.retired_at`, and now `bound` (migration
  0037). The phone that made the first Start Fresh keeps its session and never has one; nor
  does any session that came later, or one that never had Messages set up.
- **The phone.** A `session_invalid` answer with `reason` `device_replaced` adds `"proof": true`,
  the session's `"account"` and `"ended_ms"` (when the Start Fresh ended it, Unix ms) for exactly
  such a token. One type, `ResetProofVault`, owns every
  ended token on the phone: the "Sign in again" check credential (§7.7), the proofs, and the
  tokens still to ask about. Nothing else reads, writes or deletes those Keychain items
  (`reset-proof.<account>.<place>.<id>` and `reset-ask.…`: app group only, this device only
  after first unlock, like the session they were, never synced, never logged).
  - **Its rule.** A token that may be a proof leaves the phone only on the server's word that it
    is not one, as a proof older than the eight newest by the server's time, on Delete Account, or when another account signs in; never
    on the phone's clock, which can be set wrong and then right (past the server's 90 days the
    server answers that it is no proof). A failed lookup on the server answers 503, never a bare
    `session_invalid`, so the phone keeps the token and asks again.
  - **The vault first, and the only index** (review rx-adv4/rx-code5/rx-adv5). Every token
    that may have ended goes into the vault before any other copy may go: Sign Out records it
    before the erase (a pending sign-out is only the way to finish the sign-out, listed in a
    file a reinstall deletes); a pending sign-out's token leaves only into the vault (the server
    answers a sign-out 204 for a session a Start Fresh ended a moment before); a reinstall's old
    session goes into the vault before anything else. A token whose account the phone no longer
    knows is kept under a placeholder until the server names it. A live answer (200) for a token
    other than this phone's current session sends `POST /v1/auth/sign-out` for it and keeps it in
    the vault until the next start hears `session_invalid`, so checking never extends its 90-day
    expiry. A new install whose old session cannot be handed on yet reads and writes no secret
    until it can: a sign-in then fails with "Couldn't sign in. Try again." under the same
    buttons, and the same tap tries again (`SignedOutPassportTests`). A proof's place in
    the order is the server's `ended_ms`, a fact of the token: the eight kept are the eight newest
    whatever order the phone heard them in, and a proof let go and found again lands in the same
    place, never ahead of a newer one (reviews rx-adv17 to rx-adv22 found a token renewed each
    time the place was the phone's own bookkeeping). The current run's proof is the newest. A
    token not asked about yet takes the place after every one kept (whatever the clock) and has
    no room: only this phone's own sessions make them, and each start's answers drain them. A
    Start Fresh sends the account's proofs (at most eight), then its newest tokens not asked
    about yet, sixteen in all, read before anything of the Start Fresh is written; when the
    account's candidates exceed sixteen, it asks about its tokens not asked about yet first, then
    reads the list to send. If the candidates still exceed sixteen because the server could not be
    asked, the Start Fresh fails with `.offline`; if the Keychain cannot be read, it fails with
    the keychain error (`"keychain"`); in both cases nothing is written or sent and it can be
    tried again.
    Each start asks about the proofs too, so one the server no longer takes goes on its word. An
    answer that says "proof" without whose, or cannot be read, keeps the token. A token in the
    session's item with no session file to go with it is kept before a sign-in writes over it. On
    sign-in, the phone writes the new session before forgetting other accounts' proofs, so a failed
    session write never drops them; if forgetting fails after the write, it is logged and retried
    at each start. The check credential goes only once the new session is written, so a failed
    session write keeps it; if releasing it fails after the write, it is logged and retried at the
    next start. An
    answer that left before the vault was emptied (Delete Account, another account signed in)
    never writes into it. Until the vault has
    recorded it, the token stays where it was (the session's item, or a pending sign-out); a
    vault that cannot record it throws, and the caller keeps it there. A Keychain error is
    never read as "no proof".
  - **The paths.** The session's end records the answer's verdict: a proof, one to ask about (a
    bare `session_invalid`, as a request racing the Start Fresh can get), or nothing. The start,
    signing in again (also over a live token, which the server may have ended unheard) and
    Sign Out each give the session's item to the vault first; a Keychain that fails there fails
    the sign-in or the Sign Out ("Couldn't sign out."), which change nothing. A pending
    sign-out's answer is recorded before its token goes. A reinstall's old session becomes a
    pending sign-out; the check credential is never a proof's only copy. Each start asks about
    every token to ask about with `GET /v1/account/status`.
  - **The lifecycle planner (`AccountLifecycle`).** One pure planner in `MessagesCore` owns the
    order of every session and account lifecycle transition (sign-in, account switch, Sign Out,
    Delete Account, local erase, ended-session handling, the Start Fresh token read, start checks,
    and pending sign-out retries); `MessagesEngine` reads the durable state, calls
    `AccountLifecycle.plan`, and executes the steps through one executor, with all ended-token
    reads going through `ResetProofVault`. A FIFO gate on `MessagesEngine` serializes local
    lifecycle phases atomically (nested runs inside a turn proceed without deadlocking, and Sign
    Out's session-epoch check runs inside the gate), while network calls release the gate and
    destructive steps and network continuations carry and revalidate their expected session token,
    session epoch, and vault generation at the point of mutation. `State` records unreadable facts
    separately from absent items: destructive plans abort first with the keychain error when any
    fact they depend on is unknown, while `AccountLifecycle.owed` skips only steps whose facts are
    unknown and keeps the rest. Delete Account persists its deletion debt as a checked `.abort`
    step before erasing local state (so a write failure leaves the session file as a recoverable
    reference); the debt starts whole-vault and every session write first turns any pending
    deletion account-scoped (a checked `.abort` step), so a retry after a later session deletes
    only the deleted account's keys and vault entries and never wipes device items or another
    account's proofs. Each step carries a failure policy: `.abort` stops the transition before any
    destructive step runs, while `.continueAndOwe` logs and continues because whatever it left
    undone stays visible in durable state. At each start, `AccountLifecycle.owed` plans those
    unfinished cleanups from the state alone—forgetting other accounts' entries once another
    account's session is written, releasing a check credential beside a valid session, listing
    orphan pending sign-out items, queueing live vault tokens through the single pending-sign-out
    retry path, and finishing an incomplete erase or `deleteEverything` under its persisted scope.
    An `account_deleted` status answer for the check credential erases the current account only
    when the check's token id matches the invalid session file's recorded token id (or the file is
    a legacy file with no token id); a stale check for another token is dropped and answered in
    the vault without touching the current account. An interrupted Sign Out (a present session
    file whose `.session` token is listed or held as pending) keeps its pending sign-out until
    local erasure completes: `owed` plans that erase before deleting `.session` or signing the
    token out, session adoption finishes it with `.abort` before `.writeSession`, and
    pending-retry cleanup aborts `.dropPending` if the local erase fails.
  - Each Start Fresh sends the account's proofs as `ended` (base64url tokens, newest first),
    read before anything changes: an unresolved candidate overflow fails with `.offline`, and a
    Keychain that cannot read them fails with the keychain error; in both cases nothing is sent.
  - `ResetProofModelTests` checks the rule as a property for one account and its one proof:
    seeded random runs over hearing, the start, a restart, signing in again, Sign Out, a reinstall,
    the network, Keychain refusals of each item, an answer launched beside Sign Out or a sign-in
    (in the scheduler's order), and the clock both ways; the token is always held, and is a proof
    once the faults stop. Held races, Delete Account, another account and a full room are
    `ResetProofTests`.
- **The server.** At the limit only, under the account lock: one more is allowed when no
  Start Fresh in the last 24 hours was itself the one more (`retired_account_keys.extra`) and
  one of the first 16 `ended` tokens hashes to a proof of this account's current run. Every
  candidate is compared in constant time, all of them every time, and the proof is checked at the
  limit whatever else decides: every refusal runs the same lookup, and every valid candidate is
  compared (a missing or malformed list compares nothing; `TestEveryRefusalAtTheLimitTakesTheSameWork`
  checks the lookup, not timing). A missing, wrong, spent or
  other account's proof gets the same 429 as none, with the same `retry_after_s` (when fewer
  than 3 are left in the window). Under the limit the list is ignored and nothing is spent.
- **Limits, accepted by the lead (2026-12-10; 4 the same day, after review round 3) for the owner
  to see:**
  1. Anyone whose Messages the run's first Start Fresh ended qualifies. If the owner was away
     more than 24 hours after a takeover, his own Start Fresh starts a new run and ends the
     intruder's phone: the intruder qualifies, and the owner's phone, which made it, does not.
     No worse than before, when nobody got a fourth.
  2. A stolen phone of the owner's that holds the token qualifies.
  3. One more in any 24 hours, not one each.
  4. A takeover run kept going every day (each Start Fresh less than 24 hours after the last)
     for more than 90 days outlives the proof: the server's rows last 90 days. On any day the intruder does not use all 3, the owner's Start Fresh needs no proof.
- Tests: Go `TestEveryRefusalAtTheLimitTakesTheSameWork`, `TestTheOwnerGetsOneMoreStartFresh`,
  `TestTheOneMoreIsOnceInAnyDay`, `TestTheIntruderWhoStartedTheRunCannotWin`, `TestTheRunsFirstStartFreshStaysTheAnchor`,
  `TestAnotherAccountsTokenProvesNothing`, `TestAProofUnderTheLimitIsIgnored`; Swift
  `ResetProofTests`, `ResetProofModelTests`, `AccountLifecyclePlanTests`.

## 8. Account deletion at the auth layer

`POST /v1/account/delete`, guarded by a fresh re-authentication (§5.5) when the account has at
least one sign-in method. The guard keeps a phone left unlocked from erasing an identity; it is
one system sheet. In one transaction, with the account counter (§6.6) and the account row locked
`FOR UPDATE` and the grant consumed (§5.5):

0. Write the deletion-list object `deleted/<account_id>.json` (operations 5.1), before anything is
   deleted. Without a 2xx answer within 3 seconds: roll back and answer `unavailable` (503); the
   grant is unspent and the app retries.
1. Moderation's preservation, before any identity row goes: if the account is banned, its
   tombstone already exists; if an `open` report names it in `reported_account_ids`, or an
   open Site Comments report names it as the reported comment's author, write
   moderation's pending case (§7.5 there) with the tags of §6.3 for every Apple identity and
   passkey, and the handle. This spec supplies the tags; moderation owns the row.
2. For each Apple identity with a refresh token: insert an `apple_revocations` row (client id,
   token). Delete the identity.
3. Delete all passkey credentials, sessions and ops sessions (with the `NOTIFY` of §7.3), unused
   invites (and their reservations), challenges and nonces stored with its sessions, and every
   signup ticket whose `sub` equals one of the account's Apple subjects. Set `invited_by` to null
   where it names this account. Delete the email address and the account's own profile blob
   (`messages-api.md` §4A).
4. Move the handle to held, unlinked: for good if the account is banned (moderation), else for
   30 days (§6.5).
5. Run operations' `DeleteAccountData` (5.1 there): devices, queues, the rows the account sent
   that still wait in others' queues (they become `void`), attachments, and the `deletion_list`
   row.
6. Delete the account row.

Then answer 200. The revocation outbox runs after commit (§4.5). The app's order is storage
S11.6 (local data goes before this call; the token and account key after its `200`); it then
reports its passkeys unknown (§5.1). `200` is the only confirmation.

**A repeat confirms.** Step 0's object and the `deletion_list` row carry SHA-256 of the session
token that asked (`token_hash`; a dead random token's hash, kept 35 days; null for a deletion no
session asked for: Apple's notice, the 30-day `pending_handle` expiry, a restore). `POST
/v1/account/delete` with a token that matches no session but whose hash is in `deletion_list`
answers `200`. So an app whose first answer was lost repeats the call and learns the truth. Any
other dead token answers `session_invalid`: that account was not deleted by this token, and the
app asks the user to sign in to the same account to finish (storage S11.6). A missing sign-in
method (`no_account`, `passkey_unknown`) proves nothing about the account. Test D6. Concurrent sign-in to the deleted account fails at once: the
identity rows are gone, and a new Apple sign-in with the same `sub` is a new sign-up (with the
gate, it needs a new invite). Test D1 to D4.

## 9. Endpoints (bodies referenced by `messages-api.md`)

All under `/v1`. `S` = needs a session. Errors in §10. Lengths of base64url fields are of the
decoded bytes.

### 9.1 Shared response: `SignedIn`

```json
{
  "session_token": "<43 chars>",
  "session_expires_at": 1796464800000,
  "created": true,
  "account": {
    "id": "0b7c1e4e-8a53-4f0e-9a8e-3f1c2d4b5a69",
    "handle": null,
    "member_number": 4213,
    "created_at": 1796378400000,
    "state": "pending_handle"
  }
}
```

Every time in an auth body is integer Unix milliseconds, as everywhere on the wire (wire §3).
`created` is true only when this call made the account. The app then goes to the handle step. Whether
it then publishes the account's first identity or enrolls under the existing account key is
decided by the server's device list for the account (wire §4: `list: null` means first identity),
not by `created`: a sign-up can commit and lose its answer.

### 9.2 Table

| Method and path | S | Request | 2xx response |
|---|---|---|---|
| `POST /auth/apple/nonce` | for `reauth`, `link` | `{"purpose":"sign_in"\|"reauth"\|"link"}` | 200 `{"nonce":"<43>","expires_in_s":300}` |
| `POST /auth/apple` | for `reauth`, `link` | `{"purpose":…, "nonce":"<43>", "identity_token":"<jwt>", "authorization_code":"<string ≤ 512>", "allow_create": true}` | `sign_in`: 200 `SignedIn` (201 when created). `reauth`, `link`: 204 |
| `POST /auth/signup` | no | `{"signup_ticket":"<43>","invite_code":"<string ≤ 32>"}` | 201 `SignedIn` |
| `POST /auth/passkey/sign-in/begin` | for `reauth` | `{"purpose":"sign_in"\|"reauth"}` | 200 `{"challenge_id":"<22>","challenge":"<43>","rp_id":"plainbrowser.com","allow_credentials":["<b64u>"]}` (empty list for `sign_in`) |
| `POST /auth/passkey/sign-in/finish` | for `reauth` | `{"challenge_id","credential_id","client_data_json","authenticator_data","signature","user_handle"}` (all base64url) | `sign_in`: 200 `SignedIn`. `reauth`: 204 |
| `POST /auth/passkey/register/begin` | for `link` | `{"purpose":"sign_up"\|"link","invite_code":"<optional>"}` | 200 `{"challenge_id","challenge","rp_id","user_id":"<22>","user_name":"Plain","exclude_credentials":["<b64u>"]}` |
| `POST /auth/passkey/register/finish` | for `link` | `{"challenge_id","credential_id","client_data_json","attestation_object"}` | `sign_up`: 201 `SignedIn`. `link`: 204 |
| `GET /auth/methods` | yes | — | 200 `{"apple":true,"passkeys":[{"id":"<b64u>","created_at","last_used_at","synced":true}]}` |
| `DELETE /auth/methods/apple` | yes, guarded | — | 204 |
| `DELETE /auth/methods/passkeys/{id}` | yes, guarded | — | 204 |
| `POST /auth/sign-out` | yes | `{}` | 204 |
| `POST /auth/apple/notifications` | no (Apple) | `{"payload":"<jwt>"}` | 200 |
| `GET /account` | yes | — | 200 `{"account": {…as in SignedIn}}` |
| `POST /account/handle/check` | yes | `{"handle":"<≤ 64 bytes>"}` | 200 `{"status":"available"}` or `{"status":"unavailable","reason":"taken"\|"reserved"\|"length"\|"characters"\|"dots"\|"digits"}` |
| `PUT /account/handle` | yes | `{"handle":"…"}` | 200 `{"account": {…}}` |
| `POST /account/delete` | yes, guarded | `{}` | 200 `{}` |
| `/invites…` | | Minting, listing and revoking are the wire spec's §11 | |

- `allow_create: false` makes an unknown Apple `sub` answer `no_account` (404) without a
  ticket. The Share extension sends it (§12).
- Request bodies are at most 16 KB. Unknown fields are ignored (forward compatibility). A field
  of the wrong type, or a base64url field with padding or invalid characters, is
  `bad_request` (400).
- Every auth response carries `Cache-Control: no-store`.

## 10. Failure handling

| Code | HTTP | Meaning | App behaviour |
|---|---|---|---|
| `bad_request` | 400 | Malformed body | Bug; "Couldn't sign in." with Try Again |
| `apple_token`, `apple_nonce`, `apple_expired` | 401 | Token refused | "Couldn't sign in." with Try Again (a fresh nonce and sheet) |
| `apple_audience` | 401 | Token for another app or environment | Same; logged as a build mix-up |
| `apple_unavailable` | 503 | Apple's keys or token endpoint unreachable | "Couldn't sign in." with Try Again; `Retry-After: 30` |
| `passkey_challenge` | 401 | Unknown, used or expired challenge | Start over once silently, then "Couldn't sign in." |
| `passkey_malformed`, `passkey_rp`, `passkey_flags`, `passkey_key`, `passkey_origin`, `passkey_signature` | 401 | Assertion or registration refused | "Couldn't sign in." |
| `passkey_unknown` | 401 | No such credential id stored | Report it unknown (§5.1); "Couldn't sign in." |
| `passkey_mismatch` | 401 | User handle or account does not match the credential | "Couldn't sign in." Never reported unknown |
| `passkey_counter` | 401 | Counter did not grow | Retry once with a fresh challenge, then "Couldn't sign in." Logged |
| `apple_busy` | 503 | A revocation for this Apple identity is pending | "Couldn't sign in." with Try Again after `retry_after_s` |
| `passkey_exists` | 409 | Credential already registered | Treat as sign-in: run the assertion |
| `passkey_limit` | 409 | 10 passkeys | "You can't add more passkeys." |
| `invite_required` | 403 | Gate on, no code (Apple: with `signup_ticket`) | Show the invite field |
| `invite_invalid` | 403 | Wrong, used, expired or reserved code | "That invite code doesn't work." |
| `no_account` | 404 | `allow_create: false` and unknown | Share extension: the signed-out sheet (Read Later, Add to Favorites) |
| `account_banned` | 403 | Banned or tombstoned | Moderation's notice screen |
| `session_invalid` | 401 | Missing, unknown or expired token | "Sign in again to get messages." |
| `device_required`, `handle_required` | 403 | Session not bound, or no handle | Resume enrollment or the handle step |
| `session_bound`, `session_limit` | 409 | Binding refused | Bug; sign out and in |
| `reauth_required` | 403 | Guarded action without a fresh re-authentication | Show the system sheet, then retry once |
| `identity_in_use`, `apple_already_linked`, `last_method` | 409 | Link or removal refused | One sentence each in the Passport |
| `handle_invalid`, `handle_reserved`, `handle_taken` | 409 | `PUT /account/handle` refused | Red ring, "Handle unavailable" (UX plan) |
| `handle_change_too_soon` | 409 | Within 7 days | "You can change your handle again on <date>." |
| `revision_conflict` | 409 | `PUT /account/profile` on an older revision (`messages-api.md` §4A) | Read the profile again; the person's own save is written again on top |
| `rate_limited` | 429 | §11 | Wait `retry_after_s`; the Passport shows "Try again later." |
| `signups_paused` | 429 | Today's new accounts reached the service's daily limit (§11) | "New accounts are paused for now. Try again tomorrow." `retry_after_s` is the UTC day's end (review N19) |

Other rules:

- Every auth failure is logged with the code and the request id (operations 9.4), never an
  account id, an address, a token, nonce, challenge, code, credential id, handle attempt or `sub`.
- Network failure on the app side: the operation is not retried on its own except
  `passkey_challenge` once. Apple's code and the challenge are single use, so a lost response
  means a fresh start, not a resend.
- A crash after the sign-up transaction and before the response leaves an account the user does
  not know about yet. The next sign-in with the same method finds it (`created: false`, state
  `pending_handle`) and resumes the handle step. A passkey whose finish never committed is
  cleaned up by the app's pending record (§5.1).

## 11. Rate limits

Counted in Postgres in fixed windows (`INSERT ... ON CONFLICT (bucket, key, window) DO UPDATE SET
n = n + 1 RETURNING n`), so every process during a deploy overlap shares them. The key for a
source address is HMAC-SHA256(`RATE_KEY`, address), with IPv6 cut to its /64; raw addresses are
never stored. Rows are deleted one hour after their window ends. The address comes from the
header Railway's edge sets (`X-Real-IP`; proof §14), never from a client-set header. Behind
Cloudflare's proxy (the plainbrowser.com Worker), that header holds a Cloudflare edge address;
with `PLAIN_TRUST_CLOUDFLARE=1`, and only when that address is in Cloudflare's published ranges
(`httpx/cloudflare.go`), the client is read from `CF-Connecting-IP` instead.

| Bucket | Key | Limit | Window |
|---|---|---|---|
| Apple nonce, passkey begin (all purposes) | address | 30 | 1 minute |
| Same | address | 300 | 1 day |
| `POST /auth/apple`, passkey finish, `POST /auth/signup` | address | 10 | 1 minute |
| Same, failures only | address | 30 | 1 hour |
| Passkey finish failures | credential id | 10 | 1 hour (then `rate_limited` for that credential) |
| Accounts created | address | 5 | 1 day |
| Accounts created | whole service | 500 accounts that got a handle | 1 day (50 until 2026-12-09). Checked when an account is made, counted when it takes its first handle, so sign-ups that stop at the handle step never close sign-up. Past it: `429 signups_paused` ("New accounts are paused for now. Try again tomorrow."); `accounts_day` alerts at 80 % (review N19) |
| Email codes sent (§4A) | address and purpose | 5 / 10 | 1 hour / 1 day (counted only when sent) |
| Email codes sent | source address | 5 / 10 | 1 hour / 1 day (review N18) |
| Email codes sent | whole service | `PLAIN_MAIL_DAILY_BUDGET` (90); a new address may use all but the last 20, kept for re-checks (`reauth`, and a sign-in to an address that has an account) | 1 day |
| Wrong email codes | address, purpose and source address | 15 | 1 hour |
| Invite redemption failures | Apple `sub` / address | 5 / 20 | 1 hour (moderation's numbers; the 500-a-day delay as §6.3 says) |
| Handle check | account | 30 | 1 minute |
| Handle check | account | 300 | 1 day |
| Handle set or change | account | 10 | 1 hour (changes are also bound by §6.5) |
| Re-authentication attempts | account | 10 | 1 hour |
| Link, remove a method | account | 5 | 1 day |
| `POST /invites` | moderation's numbers | | |
| `POST /account/delete` | account | 3 | 1 day (only attempts past the re-check that then failed; review N16) |
| `GET /account/profile` | account | 120 | 1 hour |
| `PUT /account/profile` | account | 30 | 1 hour |
| `POST /auth/apple/notifications` | address | 60 | 1 minute |
| `POST /auth/agent` (§4B), every try | address | 5 | 1 hour |
| Same | whole service | 5 | 1 hour (a flood locks the CLI out for the rest of the hour; its session lasts 90 days, so it rarely signs in) |

- Limits are checked before any expensive work (signature checks, Apple calls).
- Delete Account is checked first and counted only when an attempt gets past the re-check: it
  then reserves one use atomically before the bucket write, in its own committed statement, so a
  rollback (the bucket, the database) keeps it and concurrent attempts never pass 3 (review N16).
  A refused or cancelled re-check, the usual first try, never counts, so two cancelled sheets
  no longer lock Delete until 00:00 UTC. A deletion that commits leaves no account to limit. The
  app shows the real wait from `retry_after_s` ("Try again in 11 hours").
- An email send reserves each of its allowances in one statement (`ON CONFLICT ... DO UPDATE ...
  WHERE n < limit`), so concurrent starts never pass a limit, and gives them back when no code
  goes out (the 30-second wait, a later limit). A failed send gives nothing back: the provider may
  have counted it, and a source retrying through an outage still stops at its limits (review N18).
- A request over a limit answers `rate_limited` with `retry_after_s` = seconds to the window's
  end, and counts nothing else.
- Sign-out and the other `GET` endpoints have no auth limit (the wire spec may set general ones).

## 12. Share extension and the other processes

- **Signed in in the app:** the extension reads the shared session token (§7.1). No sign-in.
- **Signed out:** the extension shows "Open Plain and sign in to Messages to send this." under
  Read Later and Add to Favorites (docs/decisions.md, "Share sheet: Read Later and Add to
  Favorites"; `PlainShare/ShareViewController.swift`). This is phase 1's behaviour.
- **After the §14 proof passes**, the extension may offer "Continue with Apple" and "Use a
  Passkey" for an **existing** account only:
  - Apple with `allow_create: false`; passkey sign-in only (never registration). An unknown
    account answers `no_account` and the extension falls back to the signed-out sheet. Account
    creation, the invite field, the handle step and the Passport print happen only in the app.
  - The extension's bundle id must then be in the Apple audience list if the proof shows tokens
    carry it as `aud`, and the extension App ID is grouped with the app's primary App ID for Sign
    in with Apple. It would also need a `webcredentials:` associated domain and an AASA entry
    (§3): `PlainShare/PlainShare.entitlements` has no associated domains today.
  - The resulting session is unbound. The extension never enrolls: the account key is readable
    by the app only (protocol §4). It offers the share to Read Later and leaves the unbound
    session for the app, which finishes enrollment at its next launch within the session's 24
    hours.
  - The token is written to the shared Keychain item under §7.6's lock, only if no token exists,
    so the app is signed in too.
- The Notification Service Extension never signs in. With no valid session it shows "New
  message" and nothing else.

## 13. Tests

Server tests are Go (`go test -race`) against a local Postgres with an injected clock and
random source; the JSON fixtures are shared with the Swift tests. Each row is one or more test
cases; each MUST in this spec maps to a row.

| Id | What |
|---|---|
| A1 | A valid token (test RSA key served as the key set) signs in; each check of §4.3 broken alone fails with its code |
| A2 | `alg` `none`, `HS256` (with the RSA modulus as the HMAC key), `RS512`; `kid` missing; extra JWS parts |
| A3 | `prod` audience on the `dev` service and the reverse: `apple_audience` |
| A4 | Services ID audience on the native endpoint: refused (once the callback exists, the reverse too) |
| A5 | `iat` 601 s old; `exp` 61 s past; `iat` 61 s ahead: `apple_expired`. 599 s and 59 s pass |
| A6 | Key set: unknown `kid` triggers one refetch; 100 parallel unknown `kid`s cause one fetch; fetch failure keeps the cached set until 72 h; 64 KB cap; a 1024-bit key is dropped |
| A7 | Code exchange: success stores the refresh token; failure blocks creation and linking but not a plain sign-in; a different `sub`, `aud` or nonce, or an expired `id_token`, in the response is refused |
| A8 | A nonce used twice; a nonce of purpose `sign_in` presented for `link`; a `link` nonce with another session; an expired nonce |
| A9 | Two concurrent first sign-ins with one `sub`: one account, both get sessions to it |
| A10 | Server notices: each event type and both delete spellings, `events` as object and as string, unknown `sub`, bad signature, a replayed `jti`, an event older than `authorized_at`, `iat` 61 s ahead |
| A11 | Client secret: header, claims and a raw 64-byte signature that verifies; DER-to-raw vectors V7 |
| A12 | Revocation outbox: retry schedule, `invalid_grant` counts as done, gives up after 7 days; a `held` row left by a rolled-back exchange becomes due and is revoked; sign-up or link of a `sub` with a `due` row answers `apple_busy` |
| P1 | Challenge reuse, expiry at exactly 5 minutes, wrong kind, wrong purpose |
| P2 | Two concurrent finishes with one challenge: exactly one consumes it |
| P3 | Vector V5 registers; V6 signs in with it |
| P4 | Each registration check of §5.3 broken alone |
| P5 | Each sign-in check of §5.4 broken alone, including user handle of another account and BE flipped |
| P6 | Counters: 0/0 accepted; 5 then 6 accepted; 6 then 6 and 6 then 0 refused |
| P7 | Non-`none` attestation with a junk `attStmt` registers |
| P8 | `crossOrigin: true`, `topOrigin` present, origin with a trailing slash, `http://`, an Android origin |
| P9 | The `dev` origin and RP hash on `prod` and the reverse |
| P10 | `ops` origin on app purposes and the reverse; a non-moderator on `ops`; finish without or with another pre-login cookie; ops session after role removal, ban and deletion; 12 h and 30 min limits |
| P11 | Interrupted registration (Swift): each listed refusal reports unknown; `passkey_exists` clears without reporting; network loss, 5xx, `rate_limited` and cancel keep the record; a later sign-in resolves it (success clears, `passkey_unknown` reports); an unresolved record is deleted after 30 days without reporting |
| P12 | A `reauth` or `link` challenge finished with another session or none; a finish body carrying a purpose is ignored |
| P13 | Assertion with BS set and BE clear: `passkey_flags` (signed fixture) |
| C1 | DER parser: vectors V7; non-minimal integers, negative integers, zero, n, long-form length, trailing bytes |
| C2 | COSE: missing label, wrong `kty`/`alg`/`crv`, 31- or 33-byte coordinates, a point off the curve, duplicate labels |
| C3 | CBOR fuzz (`go test -fuzz`) over attestation objects: no panic, no allocation above 64 KB, every failure `passkey_malformed` |
| H1 | Handle rules: vector table V9 |
| H2 | Two accounts racing for one handle; change limit at 7 days; held handle for 30 days and taking it back; deleted account's handle freed at 30 days |
| I1 | Invite normalisation V8; reservation between begin and finish; a second challenge cannot take a reserved code; the ticket path; gate off creates at once |
| I2 | Tombstone match on Apple `sub` and on a credential id, at sign-up and at link: `account_banned`, nothing created; vector V10 |
| I3 | Redemption at commit: an invite expiring, revoked, or its inviter put on hold between begin and finish; the away switch; two creations at `max_accounts` − 1: one succeeds; failure counts survive a rollback; 5 per `sub` and 20 per address an hour; after 500 failures in a day every attempt is delayed 2 s |
| S1 | Token hashing V3; lookup; 89 days idle passes, 90 days 1 second fails; the daily slide write happens once per 24 h |
| S2 | Unbound session: 24 h life; `device_required`; binding twice; the 11th session |
| S3 | Revocation: with `NOTIFY` delivered the stream closes within 1 s; with it dropped, within 30 s (the recheck); a dropped `LISTEN` connection closes every stream of that process; a stream closes at `expires_at`; the next request fails |
| R1 | Guarded actions without, with stale (5 min 1 s), and with fresh re-authentication; one re-authentication allows one action |
| R2 | Linking Apple with a `sub` owned by another account; removing the last method; a link finish racing Delete Account or a method removal |
| R3 | Two sessions removing the two remaining methods at once: exactly one succeeds; the removed method's sessions are revoked, the remover's kept |
| B1 | Banned account: only the endpoints of §7.3 answer; sign-in works restricted; Delete Account works |
| K1 | Token compare-and-swap: a stale `session_invalid` does not delete a newer token; the extension does not overwrite an existing token |
| U1 | No `plainbrowser://` URL or `plainbrowser.com` page the server or app builds contains a token, nonce, challenge, code or identity token (unit test over every link builder) |
| A14 | Consent revoked, the user signs in with Apple again, then the delayed `consent-revoked` arrives: ignored, the new session lives |
| R4 | A re-authentication earned with a passkey that another session then removes cannot be spent (`reauth_required`) |
| A13 | Per-`sub` lock: an exchange and a revocation for one `sub` never overlap; a due row for a `sub` with a live identity is dropped, not revoked; a rolled-back creation followed by a successful one keeps the second token alive |
| D5 | Delete of an account named in an open report writes the pending case before identities go; a banned account's handle stays held after 30 days |
| U2 | Build check: the TestFlight entitlements file has no `?mode=developer` (a script in `scripts/`) |
| D1 | Delete: every auth row of §8 gone, revocation queued, deletion list entry, handle held |
| D2 | Delete racing a sign-in and a session use: no session survives the commit |
| D3 | Delete without re-authentication on an account with zero methods |
| D4 | `pending_handle` account deleted after 30 days |
| D6 | Delete: the object is written after the grant and before any delete; a failing bucket rolls back with the grant unspent; a repeat with the same dead token answers `200`, also when the reconcile finished the deletion; another dead token answers `session_invalid` |
| R5 | Method removal writes its `removed/` object before the row goes; a failing bucket rolls back with the grant unspent; Apple's `account-delete` notice writes one too |
| S4 | Each row of §7.5 that deletes a bound session marks its device signed out in the same transaction; the device id cannot bind again; a new enrollment may drop it |
| L1 | Each limit of §11 at its number and one past; `retry_after_s` correct; limits shared across two server processes |
| X1 | Logs of every test run contain no token, nonce, challenge, code, credential id or `sub` (a test scans the captured log for the fixtures' values) |

Swift tests (scripted HTTP seam): nonce hashing V4; the app never sends the Apple name; the
`passkey_challenge` silent retry happens once; `session_invalid` deletes the token; the Share
extension's `allow_create: false`.

### Vectors

Computed 2026-12-04 with a short script; V5 and V6 were verified with Go's
`ecdsa.VerifyASN1`.

| Id | Input | Output |
|---|---|---|
| V1 | SHA-256(`plainbrowser.com`) | `539ddf240126a0400bd862a85b7003b7203d34a56b8d7887a8c2564d6982011d` |
| V2 | SHA-256(`dev.plainbrowser.com`) | `aa934ec7a36c7b60e687310898c5e46064929cf4495f7219bf61e18d618b94d2` |
| V3 | Token bytes `00 01 … 1f` | Header value `AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8`; stored hash `630dcd2966c4336691125448bbb25b4ff412a49c732db2c8abc1b8581bd710dd` |
| V4 | Server nonce from bytes `20 21 … 3f`: `ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8` | `request.nonce` and the token's `nonce`: `cf0931e168b49e987503caf18af6fe253b6b3d82a81008c3e8e1ee67c7c8dc55` |
| V8 | Invite `abcd efgh-ilo0` | Normalised `ABCDEFGH1100`; stored hash `cddfd6bae912e1bc2a70c68c4e1c86bd26a1cd95d269da564a03074e983d43ef`. `ABCD-EFGH-JKMU` (has `U`) and `ABCD-EFGH-JKM` (11 characters) answer `invite_invalid` |

**V10, tombstones.** Key = bytes `00 01 … 1f`. Apple `sub` `001234.0a1b2c3d4e5f.0123`:
`34784f67172eb228dd976e34efcb3421f0460ebb9d129a86451e786204800d61`. V5's credential id:
`759441cfc4b67322d1c6c8170a6918889683c4e85cea9196d2fe4a9668e44dfb`.

**V5, registration** (prod). Private key d =
`46f9374614dce2f0ea9351bf0d6b7aefd5d94d469d69af189856a4b53d26c164` (test only).

- Challenge `RnuYYejxMbMHuwCZd8LKr5UuDTKMbN-xHHvBn4ZKjJ8`
- `clientDataJSON` = `{"type":"webauthn.create","challenge":"RnuYYejxMbMHuwCZd8LKr5UuDTKMbN-xHHvBn4ZKjJ8","origin":"https://plainbrowser.com"}`
- Credential id `2fdf0b8047300de823af0e495081f7a3e7dd8df9` (base64url `L98LgEcwDegjrw5JUIH3o-fdjfk`)
- COSE key `a5010203262001215820ac26ef80ded099e8b7c0678f3bbf1cfde87cd3d68ea35e0862ffac8e5626a1ac22582089f3cd5b4d11b0aaa03fcc4d0c5a95e31f3327bd503620d5604e48b97fde1e94`
- authData: V1 ‖ flags `5d` (UP, UV, BE, BS, AT) ‖ counter `00000000` ‖ AAGUID 16 zero bytes ‖ `0014` ‖ credential id ‖ COSE key
- attestationObject `a363666d74646e6f6e656761747453746d74a06861757468446174615898` ‖ authData
  (`{"fmt":"none","attStmt":{},"authData":h'…'}`, 152 bytes of authData)

**V6, sign-in** with V5's credential:

- Challenge `c-2AM6LKRrcDlpsC5VvJcIckI-XLsleOfNCOWuzadU8`
- `clientDataJSON` = `{"type":"webauthn.get","challenge":"c-2AM6LKRrcDlpsC5VvJcIckI-XLsleOfNCOWuzadU8","origin":"https://plainbrowser.com"}`
- authenticatorData `539ddf240126a0400bd862a85b7003b7203d34a56b8d7887a8c2564d6982011d1d00000000` (flags `1d`: UP, UV, BE, BS; counter 0)
- Signature (DER) `3044022055a486e8480c38811d51e2e94bffec66c68f12d726b362ef3638e8b16daa22c702201b7c90c98e48d6345fc2ea31a6cd6d2b066839a1f3475a14315a3ee6a38c391d`
- The same as raw `r‖s`: `55a486e8480c38811d51e2e94bffec66c68f12d726b362ef3638e8b16daa22c71b7c90c98e48d6345fc2ea31a6cd6d2b066839a1f3475a14315a3ee6a38c391d`

**V7, DER to raw.** Input `3044022100ff01010101010101010101010101010101010101010101010101010101010101021f7f020202020202020202020202020202020202020202020202020202020202`
(r has a leading `00`, s is 31 bytes). Output r =
`ff01010101010101010101010101010101010101010101010101010101010101` (`ff` and 31 × `01`) ‖ s =
`007f020202020202020202020202020202020202020202020202020202020202` (`00 7f` and 30 × `02`), 64
bytes. Also V6's pair above.

**V9, handles.**

| Input | Result |
|---|---|
| `Ana` | `ana`, valid |
| `ab` | `length` |
| `a_very_long_handle_xx` (21) | `length` |
| `ana-b` | `characters` |
| `.ana`, `ana.`, `a..na` | `dots` |
| `_ana` | `dots` (must start with a letter or digit) |
| `12345` | `digits` |
| `abe.dev`, `ana.app` | `reserved` (domain-like) |
| `john.smith` | valid (`smith` is not a TLD at the list's date; recheck when the list is refreshed) |
| `plainjane`, `pl4in`, `team_plain`, `myplainbrowser` | `reserved` (plain-like) |
| `explain`, `theplain` | valid |
| `admin`, `4dmin`, `support` | `reserved` |
| `ańa` | `characters` (not ASCII) |

## 14. Proofs this spec relies on

Plan §14 already lists the passkey proof and the Share extension sign-in proof. This spec adds
to them what each must show:

| Proof | Pass |
|---|---|
| Passkeys (plan §14) | On Plain Dev against `dev`: `clientDataJSON.origin` is exactly `https://dev.plainbrowser.com`; attestation `fmt` is `none`; flags carry UV and BE; the counter is 0; `reportPublicKeyCredentialUpdate` renames the passkey in the Passwords app. Then on TestFlight against `prod` |
| Sign in with Apple (new, small) | On Plain Dev against `dev`: the token's `aud` is the Dev bundle id; `nonce` is the hex hash; the code exchange returns a refresh token; revoke answers 200; a server notice arrives after removing Plain in Settings → Apple Account → Sign in with Apple |
| Sign-in inside the Share extension (plan §14) | Also records the token's `aud` from the extension |
| Client address on Railway (new, small) | Behind Railway's edge, `X-Real-IP` holds the client address and a client-sent `X-Real-IP` or `X-Forwarded-For` cannot change it |

A failed origin check changes §3's origin rule; a failed `aud` check changes the audience list.

## 15. Open questions for the owner

None. Every choice above is a default the owner can overturn; the ones the plan did not make
are listed in the review history.

## 16. Review history

- **Spec change, 2026-12-04 (server lane `msg-server-2`).** §6.3's Apple path now names the answer for a signup ticket that is unknown, used or expired: `apple_expired` (401), what the first server lane built. §11: a finish request whose body cannot be decoded counts as a failed finish for its address.

- **Whole-set reconciliation, 2026-12-04 (reconcile lane): the six specs were made consistent, then reviewed together by Codex in four rounds (23, 19, 10 and 6 blocking findings; the limit was four rounds). Every finding was fixed, by narrowing where possible. Round 5 reviewed round 4's fixes and found 5 more blocking findings, fixed the same day; round 6, the last, found 2 (edits and reactions applied only from the queue, in `seq` order, storage S6.15 and S6.18; a deleted account's last list stays readable for bootstrap, protocol §10, wire §4). Round 7 reviewed those and found 4 more (own self copies pass the body and membership checks before they apply; nothing at or below `cleared_seq` returns; bundles check a prekey's upper time bound themselves; conversation history is kept while any past member's account exists), fixed the same day. Round 8, the last, found 2 (an own edit or reaction applies from its self copy once, only while its outbox item exists; a handoff import discards a record whose message was deleted after its self copy came; storage S6.18, S6.21). **Those two fixes were not reviewed again.**** Here: times in milliseconds (§9.1); invite endpoints left to the wire spec; a removed sign-in method writes a `removed/` deletion-list object before its row goes (§5.5, §4.6); a session's end is its device's end (§7.5); Delete Account writes its object first, and a repeat with the same token confirms by `token_hash` (§8); "incident" is an open report; logs carry no account id; the Share extension never enrolls; first identity is decided by the server's list, not `created`; the passkey-limit string.

- **2026-12-04, draft 1.** Decisions not in the plan: a separate `dev.plainbrowser.com` RP id; a
  server-issued Apple nonce; Plain's own 10-minute freshness on Apple tokens; signup tickets for
  the Apple invite path; invite reservation before passkey creation; any attestation format
  accepted and ignored; counter regressions refused; re-authentication guarding link, removal and
  Delete Account; unbound sessions (24 h) before device enrollment; handle change once per 7
  days with a 30-day hold; Apple server notices handled; no email or name on the server; the
  extension signs in existing accounts only.
- **Codex round 1 (2026-12-04): 18 blocking, 5 polish, all taken.** Apple notice schema (both
  delete spellings, `events` as object or string), `jti` dedupe and staleness; claims and failure
  counts committed apart from account changes; purpose and session taken from the claimed
  challenge, same-session rule for `reauth` and `link`; one account lock and atomic counters;
  deletion clears tickets, challenges and ops sessions; `held` refresh tokens and `apple_busy`;
  exact tombstone bytes, checked at link too; bans restrict sessions instead of deleting them;
  removing a method revokes the sessions it created (`auth_method`); streams recheck every 30 s
  and fail closed on a lost `LISTEN`; invite rechecks at commit and capacity serialized; attempt
  accounting; the cross-process Keychain lock and compare-and-swap; no registration on
  `.canceled` alone (a dialog with Create Passkey); `passkey_unknown` split from
  `passkey_mismatch` and the interrupted-registration record; BS implies BE on assertions; the
  ops ceremony with a pre-login cookie; code-exchange response checks and ticket life; CBOR
  wording; counter policy and retry; V7 layout; tests U1, U2 and others.
- **Codex round 2 (2026-12-04): 12 blocking, 2 polish, all taken.** `event_time` in seconds or
  milliseconds; a per-`sub` advisory lock around every exchange and revocation, and due rows
  dropped when an identity is live; `jti` written with the effects, ordering on Apple's clock;
  `auth_version` for pending links; deletion writes moderation's pending case and keeps banned
  handles; orphan cleanup only on authoritative answers; ops cookies without `__Host-`; the ops
  page's script and database pool; `user_handle` optional for `reauth`; one global lock order
  shared with moderation; moderation's invite limits and counter adopted; the ticket keeps the
  nonce; neutral dialog wording; S3 split by bound.
- **Codex round 3 (2026-12-04): 3 blocking, 2 polish, all taken.** Exchange on every Apple
  sign-in and `authorized_at` advanced on every Apple ceremony (test A14); re-authentication
  grants carry `reauth_version` (test R4); the ops sign-in page's full CSP with `connect-src
  'self'`; `ops_session_check` for per-request ops checks; P11 and I3 texts aligned. The brief
  stops at round 3, so these last fixes were not reviewed again; the lead may run a fourth round.
