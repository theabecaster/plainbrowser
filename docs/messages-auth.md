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
| Moderation (`messages-moderation.md`) | Invite codes: 12 Crockford base32 characters from 60 random bits, single use, 7-day life, stored hashed; members hold up to 3 active codes and mint up to 3 a week; the owner mints without limit; `max_accounts` (default 200) and `invite_gate` (on by default in `prod`); the away switch refuses redemption. Ban tombstones (HMAC of the Apple subject, hashes of passkey credential ids) are checked at sign-up (§6.3). Banned accounts get `account_banned`. The review page signs in with a passkey on origin `https://api.plainbrowser.com` (§5.6). |
| Operations (`messages-operations.md`) | The deletion list (account ids, 35 days) and the job runner. Account deletion (§8) writes the deletion-list entry in its transaction and leaves queues, conversations and attachments to that spec's deletion job. |
| UX (`messages-placement.md`) | Moderation places invite redemption "after the Apple or passkey sign-in and before the handle". For passkeys this spec asks for the code before the passkey is created (§5.3), so a refused code never leaves an orphan passkey in the user's Keychain. The Apple path keeps the plan's order. |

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
- A nonce is consumed by `DELETE FROM auth_challenges WHERE hash = $1 AND kind = 'apple' AND
  purpose = $2 AND expires_at > now() RETURNING ...` in the transaction that verifies the token.
  A nonce is consumed by its first use, whether the rest of the check passes or fails. Test A8.
- Purpose `reauth` and `link` nonces MUST be presented with the session that asked for them.

### 4.3 Identity token checks

The identity token is a compact JWS. The server first consumes the presented nonce (§4.2) with
the request's purpose; no such live nonce is `apple_nonce`. Then it MUST refuse the token unless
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
  when it links Apple (§5.5), and at a sign-in whose identity has no refresh token stored.
- `POST https://appleid.apple.com/auth/token`, form fields `client_id` = the token's `aud`,
  `client_secret` (below), `code`, `grant_type=authorization_code`. 10 s timeout.
- The response's `id_token` MUST pass checks 1 to 6 and 11 and carry the same `sub`; its nonce
  is not rechecked. Then `refresh_token` is stored with the identity.
- **Failure.** Account creation and linking fail with `apple_unavailable` and create nothing;
  the user tries again with a fresh Apple sheet. A plain sign-in succeeds without a refresh
  token and tries again at the next sign-in.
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
  run from the `apple_revocations` outbox (§8): retried at 1 min, 10 min, 1 h, 6 h, then every
  24 h for 7 days, then dropped and logged as `apple_revoke_gave_up` (no token in the log).
  HTTP 200 is success; 400 `invalid_grant` means already revoked and also counts as success.

### 4.6 Apple's server notices

Apple posts account events to an endpoint set on the primary App ID (one per environment; the
lead sets it in the developer portal).

- `POST /v1/auth/apple/notifications`, body `{"payload": "<JWT>"}`, at most 8 KB.
- The JWT passes checks 1 to 6 of §4.3 against the native audiences, and `iat` ≥ now − 30 days.
  Its `events` claim is a JSON string holding `type` and `sub`.
- `consent-revoked`: delete the stored refresh token (Apple revoked it). If the account has no
  passkey, revoke all its sessions; the user can sign in with Apple again and reaches the same
  account, because `sub` does not change.
- `account-delete`: delete the Apple identity. If the account has no passkey left, delete the
  account (§8), since nothing can ever sign in to it.
- `email-disabled`, `email-enabled` and unknown types: ignored.
- Answer 200 for any verified payload, including ignored types and unknown `sub`s; 400 for a
  payload that fails verification. Every handled event is idempotent.

### 4.7 The Services ID (phase 4)

Sign in with Apple outside iOS (Android, the web) uses a Services ID and a web redirect. It is
not built in phase 1. The rule now: a token whose `aud` is the Services ID is accepted only on
the web callback endpoint, and a token whose `aud` is a bundle id only on `POST
/v1/auth/apple`. The callback, its `state` and `response_mode=form_post` are specified when the
Android work starts. The Services ID is created then. Test A4 covers the separation once the
callback exists; until then the Services ID is simply not in any allowlist.

## 5. Passkeys (WebAuthn Level 3, platform authenticators)

### 5.1 The app's requests

- `ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: <RP id>)`.
- **"Use a Passkey"** first makes an assertion request with an empty `allowedCredentials` and
  `userVerificationPreference = .required`, performed with `.preferImmediatelyAvailableCredentials`.
  If it fails because no passkey is on the device, the app goes to registration (§5.3), which
  first asks for the invite code when the server says the gate is on. "Use a Passkey" is
  sign-in and sign-up in one button, as the UX plan says.
- Registration: `createCredentialRegistrationRequest(challenge:name:userID:)` with the
  server's `user_id`, name `Plain`, `attestationPreference = .none`,
  `userVerificationPreference = .required`.
- After the handle is set, the app calls `ASCredentialUpdater().reportPublicKeyCredentialUpdate(
  relyingPartyIdentifier:userHandle:newName:)` with `@handle`, so the Passwords app shows the
  handle instead of `Plain`. On a handle change, again. Failure is ignored.
- When the server answers `passkey_unknown`, and after Delete Account for each of the account's
  credentials on this device, the app calls `reportUnknownPublicKeyCredential(
  relyingPartyIdentifier:credentialID:)`, so the dead passkey leaves the user's Keychain.
  (iOS 26 API, present in the iOS 27.2 SDK.)
- No security-key provider and no AutoFill-assisted request in phase 1.

### 5.2 Challenges

- Each begin call creates one challenge: 32 random bytes, returned base64url, with an opaque
  `challenge_id` (16 random bytes, base64url). The server stores the id, SHA-256 of the
  challenge, `kind` (`passkey_get` or `passkey_create`), purpose, the session id when the
  purpose needs one, the WebAuthn user id for `passkey_create`, a reserved invite (§6.3), and
  `expires_at` = now + 5 minutes.
- Finish consumes the challenge by id with `DELETE ... WHERE id = $1 AND kind = $2 AND
  expires_at > now() RETURNING ...`, then compares SHA-256 of the challenge in
  `clientDataJSON` with the stored hash using `subtle.ConstantTimeCompare`. A challenge is
  consumed by its first finish, pass or fail. Tests P1, P2.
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
| 2 | The challenge is consumed (§5.2) with kind `passkey_create` and the request's purpose | `passkey_challenge` |
| 3 | `clientDataJSON` decodes as a JSON object; `type` is `webauthn.create`; `challenge` is base64url without padding and decodes to the stored challenge | `passkey_challenge` |
| 4 | `origin` is exactly the environment's app origin (§3). `crossOrigin` is absent or `false`. `topOrigin` is absent | `passkey_origin` |
| 5 | `attestation_object` is a CBOR map (§5.7) with text keys `fmt` (text), `attStmt` (map), `authData` (bytes) | `passkey_malformed` |
| 6 | `authData` parses (§5.8): its RP id hash equals SHA-256 of the RP id | `passkey_rp` |
| 7 | Flags: UP (bit 0) and UV (bit 2) set; AT (bit 6) set; BS (bit 4) set only if BE (bit 3) is set | `passkey_flags` |
| 8 | The attested credential id equals `credential_id` | `passkey_malformed` |
| 9 | The credential public key is an ES256 COSE key (§5.9) on P-256 | `passkey_key` |
| 10 | `credential_id` is not stored for any account (unique index) | `passkey_exists` |
| 11 | Sign-up only: the tombstone check (§6.3) | `account_banned` |

- **Attestation.** Plain requests `none` and derives no trust from attestation. `fmt` `none`
  with an empty `attStmt` is the expected case. Any other `fmt` is accepted, its `attStmt`
  ignored, and the `fmt` value logged. Refusing it would lock out a password manager that
  ignores the preference, and verifying it would buy nothing Plain uses.
- **Sign count.** The authData counter is stored as is; 0 is normal for synced passkeys.
- Stored per credential: id, account id, the COSE key bytes, the counter, BE, BS, `fmt`,
  `created_at`, `last_used_at`. At most 10 passkeys per account (`passkey_limit`).
- Sign-up then creates the account (§6.2) in the same transaction and returns a session (§7).

### 5.4 Sign-in and re-authentication

`POST /v1/auth/passkey/sign-in/begin` with purpose `sign_in` (no session) or `reauth` (session;
the response lists the account's credential ids as `allow_credentials`, and the app passes them
as `allowedCredentials`).

`POST /v1/auth/passkey/sign-in/finish` with `challenge_id`, `credential_id`,
`client_data_json`, `authenticator_data`, `signature`, `user_handle`. Checks, in order:

| # | Check | Error |
|---|---|---|
| 1 | Sizes: `client_data_json` ≤ 2048, `authenticator_data` 37 to 1024, `signature` 8 to 72, `credential_id` 1 to 1023 | `passkey_malformed` |
| 2 | The challenge is consumed with kind `passkey_get` and the request's purpose | `passkey_challenge` |
| 3 | `clientDataJSON`: `type` is `webauthn.get`; the challenge matches | `passkey_challenge` |
| 4 | Origin rules as registration check 4 | `passkey_origin` |
| 5 | The credential exists, its account is not deleted, and `user_handle` equals that account's `webauthn_user_id`. For `reauth`, the credential belongs to the session's account | `passkey_unknown` |
| 6 | `authenticator_data` parses; RP id hash matches; UP and UV set; AT clear; BE equals the stored BE | `passkey_rp` / `passkey_flags` |
| 7 | The signature verifies: `ecdsa.VerifyASN1(key, SHA-256(authenticator_data ‖ SHA-256(client_data_json)), signature)` after the strict DER parse of §5.8 | `passkey_signature` |
| 8 | Counter: if the stored and new counters are both 0, accept. If the new one is greater, accept and store it. Otherwise refuse | `passkey_counter` |
| 9 | The account is not banned | `account_banned` |

- On success: store BS, `last_used_at`, and the counter; then `sign_in` returns a session (§7)
  and `reauth` marks the session re-authenticated (§5.5).
- A refused counter is logged with the account id. The user removes that passkey and adds
  another. Synced passkeys always report 0, so this only touches hardware-like authenticators,
  where a counter going back means a cloned key.
- Failures count toward the per-credential limit (§11).

### 5.5 Re-authentication and linking a second method

Linking a sign-in method, removing one, and deleting the account each need a fresh
re-authentication with a method the account already has.

- A successful Apple `reauth` (sub equals the account's Apple identity) or passkey `reauth`
  sets `sessions.reauth_at = now()` on the session that asked.
- A guarded action consumes it in its transaction: `UPDATE sessions SET reauth_at = NULL WHERE
  id = $1 AND reauth_at > now() - interval '5 minutes' RETURNING id`. No row: `reauth_required`
  (403). One re-authentication allows one guarded action. Test R1, R2.
- **Link Apple:** nonce purpose `link`, then `POST /v1/auth/apple` with purpose `link`. The
  token passes §4.3; its `sub` MUST NOT belong to any account (`identity_in_use`, 409); the
  account MUST NOT already have an Apple identity (`apple_already_linked`, 409); the code
  exchange MUST succeed (§4.5).
- **Link a passkey:** register begin with purpose `link` consumes the re-authentication; finish
  adds the credential to the account. A link challenge is bound to the session id that asked;
  finish refuses another session (`passkey_challenge`).
- **Remove a method:** `DELETE /v1/auth/methods/apple` or `DELETE
  /v1/auth/methods/passkeys/{credential_id}`, guarded. The last method MUST NOT be removed
  (`last_method`, 409). Removing Apple queues its refresh token for revocation (§4.5).
- An account with zero methods (only reachable through §4.6) cannot re-authenticate; for it,
  Delete Account is not guarded (§8).
- Accounts are never merged. Signing up with a passkey while an Apple account exists makes a
  second account; the invite gate makes this rare in the alpha, and the Passport shows its
  sign-in methods so the user can see which account they are in.

### 5.6 The review page's passkey

The moderation spec's review page signs in with a passkey on origin
`https://api.plainbrowser.com`. The server accepts that origin only for challenges with purpose
`ops`, issued by the review page's own begin route, and only for accounts with the `moderator`
role. The app origins are never accepted for `ops`, and the `ops` origin never for app
purposes. The session it creates is the review page's cookie session, defined by moderation,
not an app session. Test P10.

### 5.7 CBOR subset

The server decodes CBOR (RFC 8949) with a small decoder of its own; the standard library has
none. It accepts only:

- Major types 0 (unsigned), 1 (negative), 2 (bytes), 3 (UTF-8 text, validated), 4 (array, only
  to skip extension values), 5 (map), and in type 7 only `false`, `true`, `null`.
- Definite lengths only. Indefinite lengths, tags (type 6), floats, `undefined` and reserved
  additional-info values 28 to 30 are refused.
- Shortest-form lengths are not required (WebAuthn does not demand canonical CBOR). A declared
  length past the end of the input is refused before anything is allocated.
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

A credential public key MUST be a CBOR map with exactly these labels and values, and any other
integer labels ignored:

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
| `roles` | Empty, or `moderator` (set by the owner with a server command) |

No email, phone, name, birthday or Apple data beyond `sub` and the refresh token.

### 6.2 Creating an account

An account is created only by `POST /v1/auth/signup` (Apple) or passkey registration finish
with purpose `sign_up`. In one transaction:

1. Check `max_accounts` and the gate (§6.3). Consume the invite.
2. Check the tombstones (§6.3).
3. Insert the account (`pending_handle`), the Apple identity or the passkey credential.
4. Insert the session (unbound, §7.2).

A unique violation on the Apple `sub` (two first sign-ins racing) rolls back and retries once
as a sign-in to the account that won, so both devices end in the same account. Test A9.

An account still in `pending_handle` 30 days after creation is deleted by the §8 path (its
invite stays consumed). Signing in to it before then resumes the handle step (UX plan).

### 6.3 The invite gate and tombstones

The gate's numbers are moderation's (§2). The mechanics here:

- **Normalising a code:** remove spaces and `-`; uppercase ASCII; map `I` and `L` to `1`, `O`
  to `0`; refuse `U` and any character outside Crockford's alphabet
  `0123456789ABCDEFGHJKMNPQRSTVWXYZ`; refuse a length other than 12. The stored value is
  SHA-256 of the 12 normalised ASCII bytes. Vector V8.
- **Apple path.** `POST /v1/auth/apple` with purpose `sign_in` and an unknown `sub` does not
  exchange the code. If the gate is off, it creates the account at once (§6.2, with the
  exchange). If the gate is on, it answers `invite_required` (403) with a `signup_ticket`: 32
  random bytes, base64url, stored hashed, single use, holding the verified `aud`, `sub` and the
  authorization code, valid 4 minutes (inside the code's 5). The app shows the invite field;
  `POST /v1/auth/signup` with the ticket and the code consumes the ticket, checks the invite,
  exchanges the Apple code and creates the account. A ticket that expires is deleted with its
  code; the user starts again with the Apple sheet. One Apple sheet covers the normal case.
- **Passkey path.** `register/begin` with purpose `sign_up` asks `invite_required` before
  returning a challenge when the gate is on and no code is given. A valid code is reserved for
  that challenge for 5 minutes (`invites.reserved_until`, `reserved_challenge`), so a parallel
  redemption cannot take it between begin and finish; finish consumes it. A code that is
  reserved by another live challenge answers `invite_invalid`.
- **Links.** A friend's invite arrives as `https://plainbrowser.com/join/<code>` (Plain
  recognises it when it loads it) or `plainbrowser://join/<code>` from the web page. Plain keeps
  the code in memory as a pending intent (UX plan) and fills the invite field. It is never
  redeemed without the user's tap.
- **Redeeming** follows moderation's attempt limits; a wrong code answers `invite_invalid`,
  never saying whether the code existed, expired or was used.
- **Tombstones.** Before creating an account, the server computes HMAC-SHA256(server secret,
  `"apple:" ‖ sub`) or HMAC-SHA256(server secret, `"passkey:" ‖ credential id`) and refuses a
  match with `account_banned`. The HMAC key is `TOMBSTONE_KEY`, 32 bytes, an environment
  variable. Moderation writes the tombstones; this spec only reads them.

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
| Unbound | Any sign-in or sign-up | 24 hours from creation, not sliding | Account, handle, methods, invites, sign-out, delete, and the protocol's identity and device-enrollment endpoints |
| Bound | The protocol's device enrollment | 90 days sliding (§7.3) | Everything its account state allows |

- Any other endpoint answers `device_required` (403) for an unbound session, and
  `handle_required` (403) for an account in `pending_handle`.
- Binding is `UPDATE sessions SET device_id = $2 WHERE id = $1 AND device_id IS NULL`; zero rows
  means the session is already bound (`session_bound`, 409). One session per device; a device
  has at most one session.
- At most 10 sessions per account. Creating the 11th deletes the least recently used unbound
  session; if all 10 are bound (more than the 5-device limit allows, so only after a bug), it
  answers `session_limit` (409).

### 7.3 Expiry and use

- A request is authenticated by one query: the session by hash, joined to its account, with
  `expires_at > now()`, the account not deleted, and not banned. Failures answer `session_invalid`
  (401) or `account_banned` (403). The two cases are distinct so the app can show the right
  screen. No in-memory cache: a revocation takes effect on the next request.
- Sliding expiry: when `last_seen_at` is more than 24 hours old, the request also runs `UPDATE
  sessions SET last_seen_at = now(), expires_at = now() + interval '90 days' WHERE id = $1`. So a
  bound session expires between 89 and 90 days after its last use. No absolute maximum.
- **Open event streams.** Revoking a session sends `NOTIFY session_revoked, '<session id>'`. The
  process holding a stream for that session closes it within 1 second. The 14-minute stream
  rollover re-authenticates in any case.
- On `session_invalid` the app deletes the token and shows "Sign in again to get messages."
  (UX plan). The extensions fail closed: the Share extension uses Save for Later, the
  Notification Service Extension shows "New message".

### 7.4 Sign-out

`POST /v1/auth/sign-out` with the session. In one transaction: delete the session; if it was
bound, mark its device signed out by the protocol's server-side operation (§2). Answers 204,
also when the session was already gone (the app is signing out either way). The app deletes the
token and its local data as the UX plan says, whatever the answer.

### 7.5 Revocation summary

| Event | Sessions revoked |
|---|---|
| Sign-out | That session |
| Device removed from the account's device list (protocol) | The device's session |
| Delete Account | All of the account's |
| Ban (moderation) | All of the account's |
| Apple `consent-revoked` with no passkey | All of the account's |
| Unbound for 24 hours, or bound and idle for 90 days | That session (expired rows are deleted by a daily job) |

## 8. Account deletion at the auth layer

`POST /v1/account/delete`, guarded by a fresh re-authentication (§5.5) when the account has at
least one sign-in method. The guard keeps a phone left unlocked from erasing an identity; it is
one system sheet. In one transaction, with the account row locked `FOR UPDATE`:

1. If banned, moderation's tombstone is already written; nothing changes here.
2. For each Apple identity with a refresh token: insert an `apple_revocations` row (client id,
   token). Delete the identity.
3. Delete all passkey credentials, sessions (with the `NOTIFY` of §7.3), unused invites,
   challenges and signup tickets of the account. Set `invited_by` to null where it names this
   account.
4. Move the handle to held, unlinked, for 30 days (§6.5).
5. Insert the account id into the deletion list (operations), which also drives deletion of
   queues, devices, conversations memberships and attachments.
6. Delete the account row.

Then answer 200. The revocation outbox runs after commit (§4.5). The app then deletes the token,
its keys and data, and reports its passkeys unknown (§5.1). A second delete call with the same
token answers `session_invalid`. Concurrent sign-in to the deleted account fails at once: the
identity rows are gone, and a new Apple sign-in with the same `sub` is a new sign-up (with the
gate, it needs a new invite). Test D1 to D4.

## 9. Endpoints (bodies referenced by `messages-api.md`)

All under `/v1`. `S` = needs a session. Errors in §10. Lengths of base64url fields are of the
decoded bytes.

### 9.1 Shared response: `SignedIn`

```json
{
  "session_token": "<43 chars>",
  "session_expires_at": "2026-12-05T10:00:00Z",
  "created": true,
  "account": {
    "id": "0b7c1e4e-8a53-4f0e-9a8e-3f1c2d4b5a69",
    "handle": null,
    "member_number": 4213,
    "created_at": "2026-12-04T10:00:00Z",
    "state": "pending_handle"
  }
}
```

`created` is true only when this call made the account. The app then goes to the handle step and
the protocol's first-device enrollment; otherwise to enrollment of this device under the existing
account key.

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
| `POST /invites` | yes, bound | `{}` | 201 `{"id":"<22>","code":"XXXX-XXXX-XXXX","expires_at"}` (the code is shown once; the server keeps its hash) |
| `GET /invites` | yes | — | 200 `{"invites":[{"id","expires_at","redeemed":false}]}` |
| `DELETE /invites/{id}` | yes | — | 204 |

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
| `passkey_unknown` | 401 | No such credential | Report it unknown (§5.1); "Couldn't sign in." |
| `passkey_counter` | 401 | Counter went back | "Couldn't sign in." Logged |
| `passkey_exists` | 409 | Credential already registered | Treat as sign-in: run the assertion |
| `passkey_limit` | 409 | 10 passkeys | "You have the most passkeys a Passport can hold." |
| `invite_required` | 403 | Gate on, no code (Apple: with `signup_ticket`) | Show the invite field |
| `invite_invalid` | 403 | Wrong, used, expired or reserved code | "That invite code doesn't work." |
| `no_account` | 404 | `allow_create: false` and unknown | Share extension: Save for Later |
| `account_banned` | 403 | Banned or tombstoned | Moderation's notice screen |
| `session_invalid` | 401 | Missing, unknown or expired token | "Sign in again to get messages." |
| `device_required`, `handle_required` | 403 | Session not bound, or no handle | Resume enrollment or the handle step |
| `session_bound`, `session_limit` | 409 | Binding refused | Bug; sign out and in |
| `reauth_required` | 403 | Guarded action without a fresh re-authentication | Show the system sheet, then retry once |
| `identity_in_use`, `apple_already_linked`, `last_method` | 409 | Link or removal refused | One sentence each in the Passport |
| `handle_invalid`, `handle_reserved`, `handle_taken` | 409 | `PUT /account/handle` refused | Red ring, "Handle unavailable" (UX plan) |
| `handle_change_too_soon` | 409 | Within 7 days | "You can change your handle again on <date>." |
| `rate_limited` | 429 | §11 | Wait `retry_after_s`; the Passport shows "Try again later." |

Other rules:

- Every auth failure is logged with the code, the account id when known, and the source
  address's HMAC (§11), never a token, nonce, challenge, code, credential id, handle attempt or
  `sub`.
- Network failure on the app side: the operation is not retried on its own except
  `passkey_challenge` once. Apple's code and the challenge are single use, so a lost response
  means a fresh start, not a resend.
- A crash after the sign-up transaction and before the response leaves an account the user does
  not know about yet. The next sign-in with the same method finds it (`created: false`, state
  `pending_handle`) and resumes the handle step. A passkey is in the Keychain only if finish was
  reached, and finish commits or rolls back in one transaction.

## 11. Rate limits

Counted in Postgres in fixed windows (`INSERT ... ON CONFLICT (bucket, key, window) DO UPDATE SET
n = n + 1 RETURNING n`), so every process during a deploy overlap shares them. The key for a
source address is HMAC-SHA256(`RATE_KEY`, address), with IPv6 cut to its /64; raw addresses are
never stored. Rows are deleted one hour after their window ends. The address comes from the
header Railway's edge sets (`X-Real-IP`; proof §14), never from a client-set header.

| Bucket | Key | Limit | Window |
|---|---|---|---|
| Apple nonce, passkey begin (all purposes) | address | 30 | 1 minute |
| Same | address | 300 | 1 day |
| `POST /auth/apple`, passkey finish, `POST /auth/signup` | address | 10 | 1 minute |
| Same, failures only | address | 30 | 1 hour |
| Passkey finish failures | credential id | 10 | 1 hour (then `rate_limited` for that credential) |
| Accounts created | address | 5 | 1 day |
| Accounts created | whole service | 50 | 1 day (alpha; an owner alert at the limit) |
| Invite redemption failures | moderation's numbers: 5 an hour per address and per signup ticket or challenge; 200 a day in all | | |
| Handle check | account | 30 | 1 minute |
| Handle check | account | 300 | 1 day |
| Handle set or change | account | 10 | 1 hour (changes are also bound by §6.5) |
| Re-authentication attempts | account | 10 | 1 hour |
| Link, remove a method | account | 5 | 1 day |
| `POST /invites` | moderation's numbers | | |
| `POST /account/delete` | account | 3 | 1 day |
| `POST /auth/apple/notifications` | address | 60 | 1 minute |

- Limits are checked before any expensive work (signature checks, Apple calls).
- A request over a limit answers `rate_limited` with `retry_after_s` = seconds to the window's
  end, and counts nothing else.
- Sign-out and `GET` endpoints have no auth limit (the wire spec may set general ones).

## 12. Share extension and the other processes

- **Signed in in the app:** the extension reads the shared session token (§7.1). No sign-in.
- **Signed out:** the extension shows "Sign in to Messages in Plain first." with Save for Later
  (UX plan §4). This is phase 1's behaviour.
- **After the §14 proof passes**, the extension may offer "Continue with Apple" and "Use a
  Passkey" for an **existing** account only:
  - Apple with `allow_create: false`; passkey sign-in only (never registration). An unknown
    account answers `no_account` and the extension falls back to Save for Later. Account
    creation, the invite field, the handle step and the Passport print happen only in the app.
  - The extension's bundle id must then be in the Apple audience list if the proof shows tokens
    carry it as `aud`, and the extension App ID is grouped with the app's primary App ID for Sign
    in with Apple. Its `webcredentials:` entitlement and AASA entry (§3) are already in place.
  - The resulting session is unbound. The extension enrolls the device only if the account key is
    readable from the iCloud Keychain item (protocol); otherwise it writes the share as Save for
    Later and leaves the unbound session for the app, which finishes enrollment at its next
    launch within the session's 24 hours.
  - The token is written to the shared Keychain item, so the app is signed in too.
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
| A7 | Code exchange: success stores the refresh token; failure blocks creation and linking but not a plain sign-in; a different `sub` in the returned `id_token` is refused |
| A8 | A nonce used twice; a nonce of purpose `sign_in` presented for `link`; a `link` nonce with another session; an expired nonce |
| A9 | Two concurrent first sign-ins with one `sub`: one account, both get sessions to it |
| A10 | Server notices: each event type, unknown `sub`, bad signature, replayed payload (idempotent) |
| A11 | Client secret: header, claims and a raw 64-byte signature that verifies; DER-to-raw vectors V7 |
| A12 | Revocation outbox: retry schedule, `invalid_grant` counts as done, gives up after 7 days |
| P1 | Challenge reuse, expiry at exactly 5 minutes, wrong kind, wrong purpose |
| P2 | Two concurrent finishes with one challenge: exactly one consumes it |
| P3 | Vector V5 registers; V6 signs in with it |
| P4 | Each registration check of §5.3 broken alone |
| P5 | Each sign-in check of §5.4 broken alone, including user handle of another account and BE flipped |
| P6 | Counters: 0/0 accepted; 5 then 6 accepted; 6 then 6 and 6 then 0 refused |
| P7 | Non-`none` attestation with a junk `attStmt` registers |
| P8 | `crossOrigin: true`, `topOrigin` present, origin with a trailing slash, `http://`, an Android origin |
| P9 | The `dev` origin and RP hash on `prod` and the reverse |
| P10 | `ops` origin on app purposes and the reverse; a non-moderator on `ops` |
| C1 | DER parser: vectors V7; non-minimal integers, negative integers, zero, n, long-form length, trailing bytes |
| C2 | COSE: missing label, wrong `kty`/`alg`/`crv`, 31- or 33-byte coordinates, a point off the curve, duplicate labels |
| C3 | CBOR fuzz (`go test -fuzz`) over attestation objects: no panic, no allocation above 64 KB, every failure `passkey_malformed` |
| H1 | Handle rules: vector table V9 |
| H2 | Two accounts racing for one handle; change limit at 7 days; held handle for 30 days and taking it back; deleted account's handle freed at 30 days |
| I1 | Invite normalisation V8; reservation between begin and finish; a second challenge cannot take a reserved code; the ticket path; gate off creates at once |
| I2 | Tombstone match on Apple `sub` and on a credential id: `account_banned`, nothing created |
| S1 | Token hashing V3; lookup; 89 days idle passes, 90 days 1 second fails; the daily slide write happens once per 24 h |
| S2 | Unbound session: 24 h life; `device_required`; binding twice; the 11th session |
| S3 | Revocation closes an open stream within 1 s (`NOTIFY`), and the next request fails |
| R1 | Guarded actions without, with stale (5 min 1 s), and with fresh re-authentication; one re-authentication allows one action |
| R2 | Linking Apple with a `sub` owned by another account; removing the last method |
| D1 | Delete: every auth row of §8 gone, revocation queued, deletion list entry, handle held |
| D2 | Delete racing a sign-in and a session use: no session survives the commit |
| D3 | Delete without re-authentication on an account with zero methods |
| D4 | `pending_handle` account deleted after 30 days |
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
(r has a leading `00`, s is 31 bytes). Output
`ff0101010101010101010101010101010101010101010101010101010101010100` ‖
`7f020202020202020202020202020202020202020202020202020202020202` (s left-padded to 32 bytes:
`007f02…02`), 64 bytes. Also V6's pair above.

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
| Sign-in inside the Share extension (plan §14) | Also records the token's `aud` from the extension, and whether the extension can read the synced account key |
| Client address on Railway (new, small) | Behind Railway's edge, `X-Real-IP` holds the client address and a client-sent `X-Real-IP` or `X-Forwarded-For` cannot change it |

A failed origin check changes §3's origin rule; a failed `aud` check changes the audience list.

## 15. Open questions for the owner

None. Every choice above is a default the owner can overturn; the ones the plan did not make
are listed in the review history.

## 16. Review history

- 2026-12-04, draft 1. Decisions not in the plan: a separate `dev.plainbrowser.com` RP id; a
  server-issued Apple nonce; Plain's own 10-minute freshness on Apple tokens; signup tickets for
  the Apple invite path; invite reservation before passkey creation; any attestation format
  accepted and ignored; counter regressions refused; re-authentication guarding link, removal and
  Delete Account; unbound sessions (24 h) before device enrollment; handle change once per 7
  days with a 30-day hold; Apple server notices handled; no email or name on the server; the
  extension signs in existing accounts only.
