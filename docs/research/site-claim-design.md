# Site claims: a site's owner manages its comments

Status: **for 1.0.1** (owner, 2026-12-22). Designed on branch `site-claim-design` (2026-12-09);
reviewed three times and simplified after the third (Review history, round 3). Phase 1's server
part (§7: steps 1, 2 and 3) is built on branch `site-claim` and on 2026-12-22 was brought up to
that day's `dev`: read "Changed on 2026-12-22" first, it wins over the rest. The owner
decided its open questions on 2026-12-09 ("Decided", below). Owner's ask, 2026-12-09: "we should have a way for users to claim a page
domain so they can manage the comments themselves; this one will take some good design; I think
the best way is with some sort of DNS record verification, but this needs to be properly thought
of and designed."

Read with `docs/research/site-comments.md` (the feature this extends; its section numbers are
cited as "comments §n"), `docs/messages-moderation.md` and `docs/messages-api.md` §16a.

## The design in short

1. A **claim** ties one thread (one host key, exactly as Site Comments keys threads) to one Plain
   account. No claim covers another host.
2. It is proven by one DNS record: `TXT` at `_plain.<host>`, value `plain-site=<token>`.
   The token is random, made for that account and that host, so nobody else can reuse the record.
3. Plain's server reads the record through three public DNS services over HTTPS and goes by
   two of the three. It never contacts a host a user names. DNS only at first; no file on the site.
4. The app shows the record, each part copyable, and checks by itself. Nobody presses Verify.
5. The record must stay. Plain looks every day. Powers need a confirmation by two services in
   the last 3 days; what the owner set lasts 7 days from the last confirmation, then the claim
   ends.
6. The zone decides disputes: whoever can delete the other's record wins, after a day's notice.
   The rules a builder needs (limits, states, edge cases) are tables in §9.
7. A site owner can: **hide** a comment, pin one, slow the thread, turn it off. Nothing else.
   **Nobody ever learns which account that is** (owner, 2026-12-09): no mark, no name, no field
   in any answer. What an owner does is done by "nytimes.com".
8. **Hidden is not gone.** A hidden comment leaves the thread and sits one tap away under "3
   Hidden by nytimes.com". An owner can demote criticism, never erase it. Only Plain removes.
9. The owner learns nothing private: no identities, no reports, no reporters, no editing, no bans.
10. Everything an owner does is logged for Plain, shown in the thread as a count, and undone
    when the claim ends.
11. Plain stays the moderator (App Review 1.2). Report and Block stay on every comment, the
    owner's too. Plain can revoke any claim.
12. Cost: three small HTTPS requests per claimed host per day. Under $2 a month at the ceiling.

### Changed on 2026-12-22

- **No switch.** The owner's rule of 2026-12-11, newer than this design: no feature flags and no
  off switches. `settings.claims_mode`, `settings.claims_powers`, `claims mode` and every row that
  branches on them (§2.6's guard "not `off`", §5.2, §5.3, §5.4, §7, S4, S37) are gone. What
  protects a shipped app is order (the server goes first) and that no comment answer changes for
  a build that does not know the new fields. What protects Plain is `claims revoke` and
  `claims deny`, which are moderation.
- **A server deploy is not undone.** An older build refuses a newer database
  (`messages-operations.md` §9.6), so a fault is fixed forward; §7's "undone by setting the switch
  back" does not hold.
- **Bans and deletions that skip the claims step.** A restore re-applies bans from the `banned/`
  objects without a ban's steps, and an older build knows no claims. The hourly
  `reconcile_site_claims` ends the live claims of accounts banned or gone.
- **The operator's log.** A claims command's `ops_log` row is written in the command's own
  transaction and loses the account at Delete Account, as comment rows do.
- **Pushes** are of the owner push's kind with `seq` 1, so each has its own collapse id and never
  replaces a "New report" alert. That kind says nothing about the site to the app, so a tap only
  opens Plain; §4.3's "a tap opens the site's thread" needs a new payload field, with step 5.
- **`claims deny add`** takes a thread key only: `com` or a typo is refused.
- **The hourly reconcile** also ends a claim on a denied host that a deny missed (one started while
  the deny ran, or left when it failed halfway).
- **The job** (§5.4) runs beside the server's other jobs and holds no connection, lock or
  transaction while it waits for DNS. Nothing wakes it: a site that comes free is looked at within
  a minute.
- **A "look now"** outlives its request, so a phone that hangs up is not read as "every service
  failed". A look that learns nothing about the holder spends none of the holder's retries and
  never puts the holder's next look off (review, 2026-12-22: a rival could otherwise keep a good
  record from being read until it lapsed).
- **Replacing a holder** needs its record gone in that very look, not merely unconfirmed.
- **Builds are told apart by what they ask for,** not by number: `site_tools` in the request (§5.2
  had build thresholds). A request without it is answered as before, byte for byte.
- **Off and Slow** by the owner sit above read-only and below Plain's own off states: Plain's off
  always wins, and `can_turn_on` says when the owner's switch is the only thing in the way.
- **No claim writes to the opt-out or host tables.** What an owner set hangs on the claim's id, so
  it is void the moment the claim ends.
- **There is no public mark on what the owner did beyond the count, the pin and the list.** Nothing
  says "by the owner" on a comment's row: it would tie an account's acts together.
- **An unclaimed site, or one with nothing hidden,** is read with the statements used before claims, plus one
  indexed probe.
- **The push** names the site (`site`), as a key and its argument, so it can be translated. A tap
  opens the site's thread.
- **The words** in §4.6 give way to `SiteClaimWording` and `SiteCommentsWording`, approved by the
  owner. "New records can take a day." is gone: after an hour the screen says "Still waiting."
- **Looks by the app:** only while the claim screen is open and Plain is in front
  (`FixedChoices.siteClaimFirstLook` and the gaps after it).

## 1. Research

Marks: **[V]** the page was fetched and read on 2026-12-09; **[S]** from a search result's
snippet only; **[M]** from memory, not checked. Dates are the page's or the event's.

### 1.1 How others verify a site

| Who | Mechanism | Bound to an account | Re-checked | What goes wrong |
|---|---|---|---|---|
| Google Search Console | Domain property: DNS only (`TXT google-site-verification=…`, or a CNAME). URL-prefix property: also an HTML file, a meta tag, Google Analytics or Tag Manager | Yes: each token belongs to one Google account; several owners verify side by side | "Periodically"; when the token is gone the owner is told and loses access after a grace period of unstated length | A token left behind lets a removed owner come back. Google added an "unused ownership tokens" list in 2024 to clean them up ([help](https://support.google.com/webmasters/answer/9008080) [V], [owners](https://support.google.com/webmasters/answer/7687615) [V], [blog 2024-04-16](https://developers.google.com/search/blog/2024/04/search-console-ownership-token-management) [V]) |
| Bing Webmaster Tools | `BingSiteAuth.xml`, a `msvalidate.01` meta tag, a CNAME to `verify.bing.com`, or import from Search Console | Yes | Synced with Search Console for imported sites | Inherits Google's proof ([blog 2019-09-13](https://blogs.bing.com/webmaster/2019/9/Import-sites-from-Search-Console-to-Bing-Webmaster-Tools/) [V]; methods [S]) |
| Mastodon `rel="me"` | The linked page must link back to the profile, in raw HTML, over HTTPS, at most 1 MB | To the profile URL | Only when the profile is saved; no scheduled check is documented | Proves a link on one page, not control of a domain; a stale check stays green ([docs, 2026-04-15](https://docs.joinmastodon.org/user/profile/) [V]) |
| Bluesky handles | `TXT _atproto.<handle>` = `did=<DID>`, or `https://<handle>/.well-known/atproto-did` | Yes, both ways: the account's own document must name the handle back | "Periodically"; a handle that stops resolving shows as `handle.invalid` | 2023-05: someone made an S3 bucket named `xrpc` and became `s3.amazonaws.com`, because the proof was a path on a shared host. The fix was the reserved `/.well-known/` path ([spec](https://atproto.com/specs/handle) [V], [incident, 2023-05-04](https://news.ycombinator.com/item?id=35820368) [V]) |
| Keybase | A signed statement in `/.well-known/keybase.txt` or a `TXT keybase-site-verification=…` | Yes: the statement is signed by the account's key | By every client, as often as it likes | Dormant since 2020 [M] ([server docs](https://book.keybase.io/docs/server) [V]) |
| Brave Creators | `/.well-known/brave-rewards-verification.txt` or `TXT brave-ledger-verification=…` | Yes | Once; the file may be removed afterwards | No ongoing proof ([help](https://support.brave.app/hc/en-us/articles/360021408352) [S]) |
| Disqus, Hyvor Talk, Giscus, Commento, Cusdis | None. Whoever registers the name owns it; "trusted domains" only limits where the embed loads | No | No | Nobody proves anything, because the site owner installs the embed. Plain has no embed, so it needs a proof ([Disqus, 2018-08-16](https://help.disqus.com/customer/portal/articles/1261429) [V], [Hyvor](https://hyvor.com/talk/docs/security) [V], [Giscus](https://github.com/giscus/giscus/blob/main/ADVANCED-USAGE.md) [V]; Commento, Cusdis [M]) |
| GitHub Pages | `TXT _github-pages-challenge-<user>.<domain>`, kept in place | Yes: the user name is in the record's name | Must stay | Made to stop other accounts taking a domain after a repo is deleted ([docs](https://docs.github.com/en/pages/configuring-a-custom-domain-for-your-github-pages-site/verifying-your-custom-domain-for-github-pages) [V]) |
| Meta domain verification | `TXT facebook-domain-verification=…`, a meta tag or a file | One business per domain [S] | "May be checked periodically" | ([docs](https://developers.facebook.com/documentation/sharing/domain-verification/verifying-your-domain) [V]) |
| ads.txt | `/ads.txt` on the registrable domain, found with the Public Suffix List; at most one redirect off the domain | No | Each crawl | Proves only that the site published the file ([IAB ads.txt 1.1, 2022](https://raw.githubusercontent.com/InteractiveAdvertisingBureau/Supply-Chain-Validation/main/ads.txt%20v1.1.md) [V]) |
| security.txt (RFC 9116) | `/.well-known/security.txt`, HTTPS, a mandatory `Expires` | No | Each read | States it is not a proof of ownership ([RFC 9116, 2022-04](https://www.rfc-editor.org/rfc/rfc9116.html) [V]) |
| Apple App Site Association | `https://<host>/.well-known/apple-app-site-association`, valid certificate, **no redirects**, fetched by Apple's CDN | Both ways: the app's entitlement names the domain back | CDN within 24 hours; devices about weekly | ([Apple](https://developer.apple.com/documentation/xcode/supporting-associated-domains) [V]) |

### 1.2 Let's Encrypt and ACME: the best-studied design

- **The answer is bound to the account.** The key authorization is the token joined to a hash of
  the account's key, with a token of at least 128 bits, so an answer made for one account is
  useless to another ([RFC 8555, 2019-03](https://www.rfc-editor.org/rfc/rfc8555.html) [V]).
- **DNS-01** reads `TXT _acme-challenge.<domain>`. **HTTP-01** reads
  `/.well-known/acme-challenge/<token>` on port 80, follows up to 10 redirects, and does not
  check certificates. Let's Encrypt tells people to remove old TXT records, because an oversized
  answer is refused ([challenge types, 2026-02-12](https://letsencrypt.org/docs/challenge-types/) [V]).
- **A standing record, the closest thing to a claim.** DNS-PERSIST-01 keeps one TXT at
  `_validation-persist.<domain>` naming the CA and the account. Its trade-off, in Let's Encrypt's
  words: the account's key becomes the secret that matters
  ([2026-02-18](https://letsencrypt.org/2026/02/18/dns-persist-01.html) [V]). The IETF draft
  (-04, 2026-12-01) replaced the readable account URL with a digest of domain, key and account
  ([draft](https://datatracker.ietf.org/doc/draft-ietf-acme-dns-persist/) [V]).
- **Several vantage points.** In 2018 researchers showed that a BGP hijack fools a single
  validator ([Birge-Lee et al., USENIX Security 2018](https://www.usenix.org/conference/usenixsecurity18/presentation/birge-lee) [S]).
  In 2022 attackers hijacked a Korean provider's addresses, got a certificate for
  `developers.kakao.com` and stole about $2M ([Princeton CITP, 2022-03-09](https://blog.citp.princeton.edu/?p=16422) [V]).
  The CA/Browser Forum now requires checks from several network perspectives (ballot SC-067,
  [2024-08-05](https://cabforum.org/2024/08/05/ballot-sc067v3-require-domain-validation-and-caa-checks-to-be-performed-from-multiple-network-perspectives-corroboration/) [V]):
  5 perspectives from 2026-12-15, at most one may disagree. It also requires DNSSEC validation
  where a zone is signed (ballot SC-085, effective 2026-03-15,
  [2025-06-18](https://cabforum.org/2025/06/18/ballot-sc-085v2-require-validation-of-dnssec-when-present-for-caa-and-dcv-lookups/) [V]).
- **Proofs get shorter lives.** A CA may reuse a domain check for 200 days from 2026-03, 10 days
  by 2029 (ballot SC-081, [2025-04-11](https://cabforum.org/2025/04/11/ballot-sc081v3-introduce-schedule-of-reducing-validity-and-data-reuse-periods/) [S]).
- **Shared hosts broke a method once.** TLS-SNI-01 was shut down on 2018-01-09: on shared
  hosting, one customer could answer for another's name
  ([Let's Encrypt](https://community.letsencrypt.org/t/2018-01-09-issue-with-tls-sni-01-and-shared-hosting-infrastructure/49996) [V]).

### 1.3 The IETF's advice for exactly this

`draft-ietf-dnsop-domain-verification-techniques-13` (2026-06-22, in working group last call,
meant as a Best Current Practice;
[text](https://www.ietf.org/archive/id/draft-ietf-dnsop-domain-verification-techniques-13.html) [V]):

- Use a TXT record at an underscore-prefixed label that names the service, never the apex (apex
  TXT sets are shared and grow large).
- A standing proof is safe only when it is bound to one account. Otherwise a later owner's copied
  token counts.
- Say how long a token is valid.
- Do not follow a CNAME unless the service itself keeps the mapping: a dangling one is a takeover.
- Use a DNSSEC-validating resolver. Without DNSSEC, ask several resolvers in different places.

### 1.4 What goes wrong

| Failure | Facts | What it means here |
|---|---|---|
| Subdomain takeover | A CNAME left pointing at a deleted cloud resource lets a stranger serve the subdomain ([Microsoft, 2026-07-24](https://learn.microsoft.com/en-us/azure/security/fundamentals/subdomain-takeover) [V]). 887 of the top 50,000 sites were open to it in 2021 ([Squarcina et al.](https://www.usenix.org/conference/usenixsecurity21/presentation/squarcina) [S]) | The stranger can serve **any file** on that host, but a CNAME at `sub` does not cover `_plain.sub`, so he **cannot** publish the TXT record [M, from RFC 1034]. This is the main reason for DNS over a file. Exception: a CNAME or NS that points at an expired domain hands over the whole name |
| Expired domains | A researcher bought a dead startup's domain and signed in to its staff's Slack, Notion and HR accounts ([Truffle Security, 2025-01-13](https://trufflesecurity.com/blog/millions-at-risk-due-to-google-s-oauth-flaw) [V]). 2,818 npm maintainers had mail on expired domains ([The Record, 2022-02-11](https://therecord.media/thousands-of-npm-accounts-use-email-addresses-with-expired-domains) [V]) | A one-time proof goes stale. The record must stay and be read again |
| User-content hosts | In the Public Suffix List's PRIVATE section on 2026-12-08: `github.io`, `pages.dev`, `blogspot.com`, `myshopify.com`, `notion.site`, `netlify.app`, `vercel.app`, `web.app`, `herokuapp.com`, `wixsite.com`, `carrd.co`. **Not listed:** `substack.com`, `medium.com`, `wordpress.com`, `tumblr.com`, `squarespace.com`, `neocities.org`, `weebly.com`, `glitch.me` ([list](https://publicsuffix.org/list/public_suffix_list.dat) [V]). Its maintainers: a listing "is not a security endorsement", and updates reach clients late ([repo](https://github.com/publicsuffix/list) [V], [guidelines](https://github.com/publicsuffix/list/wiki/Guidelines) [V]) | The list cannot say where one site ends. A user of `github.io` or `pages.dev` can serve `/.well-known/` files [V for GitHub, M for the rest]; a user of Blogspot, Substack, Medium, Shopify or Notion cannot [M]. None of them can write a TXT record for their subdomain |
| Wildcards | A wildcard answers underscore names too ([RFC 4592](https://www.rfc-editor.org/rfc/rfc4592.html) [V], [RFC 8552 §1.4](https://www.rfc-editor.org/rfc/rfc8552.html) [V]). Some sites answer 200 for every path [S] | Never accept "a record exists". Compare the whole value, which names the host's own token |
| One poisoned or hijacked resolver | Above (1.2) | Ask several, need agreement |
| Provider quirks | Gandi lowercases TXT values ([Google Workspace, 2026-12-03](https://knowledge.workspace.google.com/admin/domains/domain-registrar-limitations-for-creating-txt-records) [V]). Panels append the zone, making `_x.example.com.example.com` [S]. Some refuse underscores in names [S]. Some add quotes or split the value [M]. A TXT string holds 255 bytes; several are joined without spaces ([RFC 7208 §3.3](https://www.rfc-editor.org/rfc/rfc7208.html) [V]). Cloudflare's CNAME flattening breaks CNAME proofs at the apex ([Cloudflare, 2026-04-16](https://developers.cloudflare.com/dns/manage-dns-records/troubleshooting/cname-domain-verification/) [V]) | Lowercase letters and digits only; short value; TXT, never CNAME; trim quotes and join strings; look for the doubled name and say so |
| Delay | A "no such name" answer is cached for the zone's SOA minimum, often 1 to 3 hours ([RFC 2308](https://www.rfc-editor.org/rfc/rfc2308.html) [V]). Google: "up to two or three days" ([help](https://support.google.com/webmasters/answer/9008080) [V]). Let's Encrypt: "often as much as an hour" [V] | Looking too early makes the wait longer. Look late, look rarely, keep looking for days |
| People | Tokens "accidentally left behind after owners have moved on" (Google, above). Stolen DNS logins were used to change records in 2019 ([CISA ED 19-01](https://www.cisa.gov/emergency-directive-19-01) [S]). Agencies and developers often hold a small business's DNS [M] | Whoever writes the zone holds the claim, for as long as his record stays. Tell him when the record goes, let the zone's current writer replace him |
| A server made to fetch | A name can resolve to a safe address for the check and an inner one for the connection; redirects lead inside; `::ffff:` and `::` forms slip past filters ([OWASP](https://cheatsheetseries.owasp.org/cheatsheets/Server_Side_Request_Forgery_Prevention_Cheat_Sheet.html) [V], [Ayer, 2019-12-20](https://www.agwa.name/blog/post/preventing_server_side_request_forgery_in_golang) [V]) | The DNS design below never connects to a user-named address. The rules for a file fetch are written down for the day one is added (§2.4) |
| Owner powers used to censor | Fashion Nova hid reviews under four stars and paid $4.2M ([FTC, 2022-03](https://www.ftc.gov/news-events/news/press-releases/2022/03/ftc-finalizes-order-fashion-nova-over-allegations-it-blocked-negative-reviews) [S]). Fraudsters claim Google Business Profiles and lock the owner out ([BBB](https://www.bbb.org/article/scams/26465-bbb-scam-alert-dont-let-scammers-steal-your-google-business-profile) [S]). Trustpilot now shows how many reviews a business flagged ([Trustpilot](https://corporate.trustpilot.com/legal/for-everyone/action-we-take) [S]). Reddit shows "[removed]" for a moderator's removal ([The Markup, 2021-12-16](https://themarkup.org/news/2021/12/16/the-shadows-of-removed-posts-are-hiding-in-plain-sight-on-reddit) [S]). X lets a post's author hide replies, which anyone can still open [M] | Show what the owner did, in the thread. Keep hidden comments reachable |

Site Comments' own history points the same way (comments §3): Third Voice and Genius were fought
by site owners who had no say; Google Sidewiki let owners claim the first comment.

### 1.5 What Plain takes from this

1. DNS TXT at an underscore label, bound to the account, kept in place, read again every day.
2. No CNAME, no apex record, no file in the first version.
3. Agreement between independent resolvers that validate DNSSEC.
4. The proof gives only powers that can be undone, so a wrong proof costs little.
5. Leftover records are the known weak point: let the zone's writer replace the holder.

## 2. What a claim is

### 2.1 The unit: one thread

**A claim covers exactly one thread key** (comments §4): `nytimes.com` (which is also
`www.nytimes.com`) and `cooking.nytimes.com` are two claims.

Why not the registrable domain with its subdomains:

- Threads are keyed by host because the owner asked for that. A claim that covered other hosts
  would need the Public Suffix List to say where a site ends, and the list is not made for that
  (§1.4): `substack.com` and `wordpress.com` are not on it.
- DNS already gives the parent its due. Whoever runs `example.com`'s zone can add
  `_plain.blog.example.com` and claim that thread too. A subdomain handed to someone else (its
  own zone) is theirs to claim. No inheritance rule is needed.
- One rule, one record per thread, nothing to explain.

**Hosts nobody can claim in the app** ("This site can't be claimed."):

- A host that is itself a public suffix, in either section of the list (`co.uk`, `github.io`,
  `blogspot.com`). Their operators write to Plain.
- A host on Plain's denied list, or under a name on it: the table `site_claim_denied` (§2.7),
  seeded by the migration with shared DNS services where strangers can add records under one
  name (dynamic DNS providers). One list, in the database.
- A host over 246 bytes: `_plain.` would not fit in a DNS name.
- A host directly under a suffix in the list's PRIVATE section (`alice.github.io`,
  `shop.myshopify.com`), and hosts under the big hosting names the list lacks (`substack.com`,
  `wordpress.com`, `tumblr.com`, `medium.com`: seeded in the denied list). Their users cannot
  write DNS there, and would wait a week for nothing. A few such suffixes do give customers
  DNS; their owners cannot claim until a design for that exists (round 3 cut `claims grant`).

The list is the copy inside `golang.org/x/net/publicsuffix`, which the server already depends on
(dated 2026-02-06 in v0.58.0). It is used for refusing public suffixes and the hosts right under a private one, and for
grouping hosts by registrable domain in the limits. A stale list
lets one new suffix through; it never widens a claim. The record's short name (§4) comes from the
zone itself, not from the list.

**User-content hosts.** `alice.github.io` is Alice's site, but she cannot write DNS for it, so
she cannot claim it in the first version. She can with a custom domain. See §2.4.

### 2.2 Who holds it

- **One Plain account**, known only to itself and to Plain (§3.5). A business uses one
  account; Plain has no organization accounts.
- **Co-moderators** come later (§3.2, step 11), invited by handle, privately, with the power to hide only.
- A banned account, or a deleted one, holds nothing: its claims end at once.
- Whoever holds the account holds the claim. Passkeys and Sign in with Apple are its protection,
  as for everything else in the account.

### 2.3 The proof

One DNS record, shown by the app:

| Part | Value | Example for `nytimes.com` |
|---|---|---|
| Type | `TXT` | `TXT` |
| Name | `_plain` before the host | `_plain.nytimes.com` (in most panels: `_plain`) |
| Value | `plain-site=<token>` | `plain-site=k7f3m2qx9d4hvw8zr5tn6pb1cy0jgsae` |

- **The token** is 20 random bytes from the system's generator, written as 32 lowercase base32
  characters (160 bits). The server makes it when the claim is started and stores it on the
  claim's row: one token per account and host. Another account that starts a claim for the same
  host gets a different token, so copying someone's published record proves nothing.
- **No handle in the value** (review, 2026-12-09; a first draft had `plain-site=<handle>.<token>`
  so that whoever adds the record sees who gets the site). Handles change, and a freed handle
  can be taken by a stranger: the zone would then name the wrong person for as long as the
  record stays. And since the owner's decision of 2026-12-09 nothing may name the holder at
  all (§3.5): the token is random, stored only on the server, and derived from nothing, so only
  the server can tell which account a record belongs to.
- **Lowercase letters, digits, `=` and `-` only**, 43 bytes: it survives panels that
  lowercase, and fits one TXT string.
- **Name `_plain`.** Underscore labels are not host names, so no site visitor, mail system or
  hosting customer gets that name by registering a subdomain (the reason ACME, DMARC and Bluesky
  use them). It names the service, as the IETF draft asks.
- **A token is used once.** When a claim ends for any reason, its token is dead. A new claim by
  the same account for the same host gets a new token. So a record left in a zone after a claim
  ended brings nothing back.
- **The record must stay.** Removing it is how a claim is given up from the site's side.

What is accepted as "the record is there", for one resolver's answer:

1. The answer holds TXT records whose owner name is exactly `_plain.<host>`.
2. The answer holds **no CNAME**. A wildcard `*.example.com CNAME parked.example.net` would
   otherwise let whoever runs, or later buys, the target answer for every name.
3. One of the TXT records, with its strings joined, trimmed of spaces and of one pair of
   surrounding `"`, equals the stored value byte for byte.
4. Other TXT records at the name are ignored (other accounts' claims sit there, §2.6). At most 16
   records and 4 KB are read; more is "Plain can't read this site's records."

No rule on the record's TTL: a resolver reports the time left in its own cache, capped by its
own limits, not what the zone set, so a rule on it could not be enforced (review round 2). What
bounds a deleted record's afterlife is the resolvers' caps (hours, §8.5) and the lease (§2.5).

### 2.4 A file on the site: not in the first version

Decided: **DNS is the only proof at first.** A `/.well-known/` file is weaker in three ways the
research shows (§1.4): a taken-over subdomain can serve it; on a shared host the list of "who owns
which name" is nobody's promise; and it makes Plain's server connect to addresses a stranger
picks. Site builders that non-technical owners use (Squarespace, Wix, Shopify, GoDaddy) offer a
TXT field and no way to place a file, so the file would help mostly developers.

It has one real use: sites on hosts where the user controls files and never DNS
(`alice.github.io`, `alice.pages.dev`). The owner decided against it for now (2026-12-09). The
rules are fixed here so that, if it is ever wanted, they are not improvised:

- Only for a host exactly one label under a suffix on Plain's own short list
  (`claim-file-suffixes.txt`: suffixes Plain checked by hand, where each subdomain is one
  customer and the customer cannot serve files for another). Never the PRIVATE section wholesale.
- `https://<host>/.well-known/plain-site.txt`, body exactly the value of §2.3, `text/plain`, at
  most 512 bytes read, status 200.
- **No redirect is followed, ever.** HTTPS only, port 443, certificate valid for the host.
- The server resolves the host through the same three resolvers, refuses unless every A and AAAA
  answer is a public address, then connects to one checked address itself (`net.Dialer.Control`
  refuses anything else at connect time): only globally routable unicast addresses, that is,
  nothing in IANA's IPv4 and IPv6 special-purpose registries (loopback, private, link-local,
  CGNAT, benchmarking, documentation, multicast, reserved, unspecified, unique-local, 6to4,
  Teredo, IPv4-mapped and NAT64 forms). TLS names the host (SNI and certificate check) though
  the connection is to an address. No proxy from the environment, no cookies, no
  `Authorization`, a fixed `User-Agent`, 5 s in all, one connection per check, at most 2 running
  at once on the whole server.
- Same daily re-check, same pause and end.

### 2.5 How the server checks

**Where it asks.** Three public resolvers, over DNS-over-HTTPS in the standard wire format (RFC
8484), built with `golang.org/x/net/dns/dnsmessage` (already in the server's modules, no new
dependency):

- `https://cloudflare-dns.com/dns-query`
- `https://dns.google/dns-query`
- `https://dns10.quad9.net/dns-query` (Quad9's service without its threat list; it validates
  DNSSEC like the others, [Quad9](https://www.quad9.net/service/service-addresses-and-features/) [V])

(All three endpoints read in the resolvers' own docs, 2026-12-09; §8.5.)

Why these and not Plain's own lookups:

- **The server only ever connects to three fixed names.** No request goes to a host or an
  address a user chose. That removes the whole class "make the server fetch something" (§1.4).
- Three operators on three networks are three vantage points Plain does not have to run. To fool
  a check, an attacker must fool two of them at once.
- All three validate DNSSEC. For a signed zone a forged answer comes back as a failure, not as
  data. The check stores whether the answer was validated (the `AD` bit), for the log.
- TLS to each resolver, with normal certificate checks, protects the path from Railway.

**One check** asks all three for `TXT _plain.<host>`, side by side, and sorts each answer:

| Answer | Meaning |
|---|---|
| `found` | The value is there (§2.3 steps 1 to 4) |
| `absent` | The name does not exist, has no TXT, or has TXT without this claim's value |
| `alias` | A CNAME or DNAME is in the answer |
| `broken` | Anything else: SERVFAIL or any code but NOERROR and NXDOMAIN, a truncated answer, not a response, the wrong question, a timeout, an HTTP error, too large, unreadable |

The question is sent with checking enabled (`CD` clear) so the resolver validates. Owner names
are compared without regard to ASCII case (resolvers may send mixed case back).

- **There:** at least two `found`.
- **Gone:** at least two `absent` or `alias`.
- Anything else is **unknown**: no proof event (§9.2); the host is looked at again sooner.

A plain majority, so no single resolver can confirm, keep alive, or veto. One resolver's word
never confirms anything and never keeps a claim alive.

**One lookup per host, not per claim.** All claims on a host read the same name, so a check
fetches the name once. Its answer can move only a bounded set of claims: the holder, the waiting
claims, and the claims whose value is among the TXT records found (at most 16 per answer, §2.3).
A pending claim whose value is not found does not change, so it is not even loaded: strangers
who start many claims on one host add no work to that host's checks (review round 3). Pending
and waiting claims end by their own clock (§9.2), in a separate sweep, 500 rows a statement.

**Two clocks on a held claim, both set only by a confirmation, both read at the moment of
use**, whatever the job did or did not do:

| Clock | Set to | Governs |
|---|---|---|
| `confirmed_until` | the confirming check + 72 hours | **Powers** and the public `claimed`: state `active` and `now < confirmed_until` |
| `effects_until` | the confirming check + 7 days | **Settings** (hides, pin, mode): they apply while the claim is not ended and `now < effects_until` |

**Clock events come before proof events (review round 3).** A claim whose `effects_until` has
passed is ended (`lapsed`) before any answer is applied to it, at equality too, even when the
same check finds the record. So settings that ran out never come back: the next holder, the same
account included, starts clean with a new token. A job that is late, overloaded or down keeps
nobody in power and keeps no thread closed; the clocks are conditions in every query.

**When it looks** (one schedule per host: the earliest of what its claims need):

| The host has | Next look |
|---|---|
| A new pending claim | 15 minutes after the claim was started, then 1 hour, then every 2 hours until 72 hours, then every 12 hours until the claim's 7 days end. "Look now" from the claim's screen as well (§9.1) |
| A holder that became active | 1 hour and 13 hours after it became active (a claim won through a short hijack dies here, once the caches forget, §8.5), then every 24 hours, give or take 2 hours |
| A paused holder | Every 6 hours, and "look now" |
| Only waiting claims | Every 24 hours |
| A holder that just ended | At once, so a waiting claim can take over |
| An unknown answer | Again in 15 to 90 minutes, at most 4 times a day for one host; then the normal schedule. Powers end by the lease if no confirmation comes |

Why the first look waits 15 minutes: a look before the record exists gets "no such name" cached
for up to hours (§1.4). Round 3 cut the "nothing until the Value is copied" rule: it needed the
app to report a copy, a stored time, a refund of the daily allowance and a cleanup path, for a
small gain. "Look now" when the claim screen comes to the front covers the person who is quick.

**How the job runs.** Every minute, inside the server's job runner, for at most 20 seconds:

1. The clock events of §9.2, in statements of 500 rows.
2. In one short transaction, it takes up to 120 due hosts (`next_check <= now`, no live lease),
   held hosts first, the held ones whose lease ends soonest first, and gives each a lease of 2
   minutes with a new sequence number. No transaction is open during the lookups, and no
   database connection is held across them.
3. At most 16 checks at once. It starts no new check after 20 seconds; leased hosts it did not
   reach are freed.
4. Each answer is applied in one transaction that first locks the host's row and checks that the
   lease is still its own (same sequence number); a stale answer is dropped. So two checks of
   one host never apply out of order, and "look now" never waits on the job: if the host is
   leased, it answers the claim as it stands.

Limits: §9.1.

### 2.6 How long it lasts, and who wins

| State | Means | Powers |
|---|---|---|
| `pending` | Started; the record has not been confirmed | None |
| `active` | The record was confirmed; this account holds the thread | All of §3, while `now < confirmed_until` |
| `waiting` | This account's record is confirmed, but another account holds the thread, or this account is at its cap | None |
| `paused` | Was active; the record is confirmed gone | **None.** What was set stays in force until `effects_until` |
| `ended` | Over, for good. Reasons: `released`, `expired`, `lapsed`, `replaced`, `revoked`, `denied`, `account_deleted`, `banned` | None; what was set is undone |

The complete transition table is §9.2. In words:

- **Only one claim per host is `active` or `paused`.** That claim is the holder.
- **Gone means paused at once.** No grace period with powers. The holder gets one push ("Plain
  can't find nytimes.com's record.") and the claim's screen says the same.
- **How fast, honestly.** Counted from the last confirmation, by the clock: powers at most 72
  hours, settings at most 7 days. Counted from the deletion of the record, Plain promises
  nothing exact: resolvers may serve a cached answer for hours, and after a change of name
  servers the old servers may keep answering until the delegation is forgotten too (Google's
  FAQ describes that case). Usually a claim is paused within a day and a half of the deletion.
- **Paused, then ended (`lapsed`)** when `effects_until` passes: 7 days after the last
  confirmation. If the record comes back before (a DNS move that dropped it), the claim is active
  again by itself, same token, nothing to redo.
- **While paused, what the owner set stays**: hidden comments stay hidden, the pin stays, slow
  and off stay. Why: a DNS accident must not unhide 200 comments and reopen a thread for a week
  and then hide them again.
- **When a claim ends, everything it set is undone** in the same transaction: hidden comments
  return, the pin goes, the mode is open again. The log stays. The next holder starts clean.
- **Two claimants: the zone decides.** A second account can always start a claim on a claimed
  host. When its record is confirmed it is `waiting`, and its screen says that someone else
  manages the site, never who, and shows the holder's whole record value to delete (it is
  public in DNS anyway; a prefix could match a third claimant's, review round 3). Whoever can
  delete the other's record controls the zone.
- **Replacement, one rule (simplified in round 3).** When the holder is paused and a check
  confirms a waiting claim, `replace_after` is set to 24 hours later, once; it is cleared only
  when the holder's own record is confirmed again. At the first check at or after
  `replace_after` that confirms a waiting claim while the holder is still paused, the holder
  ends `replaced` and that waiting claim becomes active. If no waiting claim is confirmed then,
  nothing happens: the holder stays paused, and lapses at `effects_until` as always.
  `effects_until` is never lowered. The 24 hours are the holder's notice.
- **Who takes over.** With no holder, the claims that one check confirms are ranked: waiting
  claims before pending ones, then the oldest first. The first one that passes activation's
  guards (below) becomes active; the others are `waiting`.
- **Activation's guards**, read in the transaction that activates: Site Claims not `off`; the
  account is not banned; the host is not denied, for everyone or for that account; the account
  holds fewer than 20 sites. A claim that fails the cap stays or becomes `waiting` ("Finish or
  remove a site first."). One that fails the others ends (`denied` or `banned`).
- **Unfinished claims end by the clock**: a pending claim 7 days after it started; a waiting
  claim 30 days after it started. A waiting claim whose record is confirmed gone goes back to
  `pending`, with 7 more days, never past its 30. Expiry comes before proof, at equality too.
- **When a holder ends any other way** (released, revoked, banned, deleted), the host is checked
  at once, and the thread goes to the claim that check ranks first.
- **Ended is final.** No route or command changes an ended claim or its reason.
- **A domain that changed hands** is the same case: the new owner's zone does not hold the old
  record, the old claim pauses at its next check, the new owner claims.
- **Giving it up:** Stop Managing in the app (`released`), or deleting the record. Stop Managing
  on a claim that never held the thread deletes it outright: it did nothing, so nothing is kept.
- **Handing it to a colleague**: the colleague claims with their own record and the old one is
  deleted; the thread starts clean.

### 2.7 Disputes and Plain's override

| Case | Answer |
|---|---|
| Two people both say it is theirs | The zone decides (§2.6). Plain does not judge papers |
| A big site's staff says "we never asked for this" | Someone who can write their DNS did. They delete the record (the claim pauses at the next check) or write to Plain, which revokes and can deny the host |
| A trademark holder objects to a claim on someone else's domain | A claim says only "someone who controls this domain's DNS manages its thread", and names nobody. A complaint about the domain is a domain dispute (UDRP, a court); its result changes the DNS, and the claim follows. Plain revokes on a court order |
| An owner hides every critic | Allowed, and shown (§3.2). Plain steps in when hiding is used to harass a person, or on its own judgement |
| A claim made with a stolen DNS login | The real owner deletes the record; Plain revokes on request. All it did is undone when it ends |
| A site without DNS of its own (`alice.github.io`), or a public suffix's operator | Cannot claim (§2.1). Round 3 cut `claims grant`: a second kind of claim with its own lease, replacement and cap rules was the largest source of undefined cases. If owners ask, it comes back as its own design |

Plain's commands (`plain-server`, each writes `ops_log`):

| Command | Does |
|---|---|
| `claims mode off\|staff\|on` | The switch (§7) |
| `claims list [--host <host>] [--account <@handle>]` | Claims and their state |
| `claims show <host>` | The claims on the host, the schedule and the log |
| `claims probe <host>` | Asks the three resolvers now and prints their answers; changes nothing. Live DNS: run by hand, never in tests |
| `claims revoke <host> --note <text>` | Ends the host's holder (`revoked`) and bars that account from the host (a row in `site_claim_denied` with the account). Others' claims stay: they hold their own proof. No holder: an error, nothing written |
| `claims revoke --account <@handle> --note <text>` | Ends every live claim of the account and bars it from each of those hosts |
| `claims deny <host> add\|remove [--exact] --note <text>` | The denied list: the host and every host under it, or with `--exact` that host alone. `add` ends every live claim the entry covers (`denied`), 500 a transaction until none is left; the denied test also guards activation, so nothing it covers can become active meanwhile. `remove` changes no ended claim |
| `comments host`, `comments optout`, `comments mode` | Unchanged, and **always stronger** than a site owner's setting (§3.1). A claim never touches `comment_optouts`; round 3 cut `claims adopt-optout`: a holder of an opted-out host sees the off state without a button, and Plain removes the opt-out with `comments optout` if it agrees |

Every new active claim sends the owner a push ("New site claim"), at most one an hour, counted
apart from report pushes so claims can never crowd out a report. Plain does not approve claims beforehand: DNS control of a host is control
of the site, and every power is undoable.

## 3. What a site owner can do

### 3.1 The stance

**The thread is Plain's public room about the site. The site's owner is its host, not its
publisher.** Reasons:

- It is what the thread already says: "Public comments from people who use Plain."
- A site owner already has the strong right, decided on 2026-12-04: no thread at all (the
  opt-out). What is new is everything gentler than that.
- People post there because the site cannot delete them. If owners could erase, every thread
  about a company would become its marketing, and Plain would be the one hiding it.
- Plain is answerable for what stays up (App Review 1.2, the DSA). It cannot hand removal to
  people it does not know.

So: **an owner can demote and can close; only Plain removes.**

### 3.2 The powers, smallest useful set first

| # | Power | What it is | The abuse it opens, and the answer |
|---|---|---|---|
| 1 | **Nothing that shows.** The owner's own comments and replies look like anyone's: no mark, no label, no order. The thread says only that the site can hide comments (§3.4) | None: there is nothing to pass as |
| 2 | **Hide / Unhide** | A hidden comment (and, for a top-level one, its sub-thread) leaves the thread and its counts, and is listed under one row at the top: "3 Hidden by nytimes.com". A tap opens them, readable by everyone, with everything a comment has: Reply, Like, Report, Copy Text, Send in Messages. Unhide puts it back. A hide changes where a comment is listed and nothing else: not its state, its expiry, its stored counts or who may answer it | Burying criticism. Answer: it stays one tap away, the count is on the thread's first screen, every hide is logged, and all of it returns when the claim ends |
| 3 | **Off / On** | The existing opt-out, now self-service: "This site's owner turned off Site Comments." Comments are kept, hidden, and return with On | Silencing a live discussion. Already the owner's decision of 2026-12-04; now it needs a proof instead of an email |
| 4 | **Slow** | The existing slow mode: one comment per person per 10 minutes | Little: it applies to everyone, the owner too |
| 5 | **Pin one** | One visible top-level comment shows first, with `pin.fill`. Anyone's comment, the owner's too | A pinned ad or a pinned scam link after a stolen claim. Answer: one pin, reportable like any comment, gone when Plain removes the comment or the claim ends |
| 6 | **Hide All from a person** (later) | That person's future comments on this thread arrive hidden | A standing mute of one critic. Same answer as Hide: readable under the hidden row. It is not a block: the person can post, and is never banned anywhere |
| 7 | **Co-moderators** (later) | Up to 3 accounts, invited by handle, who accept. They can hide and unhide. No pin, no mode, no naming others; invited and shown only privately, like the holder | A hired hand hiding for the owner. Each hide is logged under the account that did it |

**Rejected: showing the owner what was reported**, even the category alone (review,
2026-12-09). An owner can post bait from a second account and watch whether it shows as
reported; on a quiet thread that names the reporter. An owner reads the same public thread as
everyone and reports like everyone.

What "Hide" asks: nothing. One tap, no reason, no confirmation (it affects one item and is
undone by Unhide; ui-reference "Confirmations"). If a comment breaks Plain's rules the owner uses
**Report**, like anyone; Plain's queue marks reports from a thread's holder so they are read
first.

**Who is told.** Everyone, the same way: the hidden row and the comment's place under it. The
author gets no push; opening the thread, they find their comment under "Hidden by nytimes.com".
Nobody is told who reported what.

### 3.3 What a site owner never gets

- Any identity beyond the public handle: no email, no account id beyond what every reader gets,
  no address, no device, no "same person as".
- Any Messages content, ever. The claim touches only that host's public thread.
- Reports' reporters, notes or counts.
- Other people's words: no editing.
- A voice as the site. The owner comments as themselves, like anyone (§3.5).
- Removal. A comment an owner hid still exists and is still readable.
- Bans, word filters of their own, link rules, limits, or any setting outside their one thread.
- Readers: who opened the thread, how many, from where. Plain keeps none of it (comments §5).
- A way to reopen what Plain closed. The effective mode of a thread is the strictest of: Plain's
  global mode, Plain's switch for the host, and the owner's setting. An owner's On never beats
  Plain's Off or Slow.
- A way to stop Report or Block on any comment, their own included.

### 3.4 How the thread shows it, in the fewest words

| Thread | First line (footnote, ink secondary) |
|---|---|
| Unclaimed (today) | "Public comments from people who use Plain. Not run by nytimes.com." |
| Claimed | "Public comments from people who use Plain. nytimes.com can hide comments." |
| Claimed, with hidden comments | The same, then the row "3 Hidden by nytimes.com" (footnote semibold, ink secondary, 44 pt, a `chevron.forward`) |
| Paused | The unclaimed line. The hidden row stays while anything is hidden |

The pinned comment shows `pin.fill` before its handle and nothing else: no "Pinned by". The
glyph says it, and only the site can pin. VoiceOver: "Pinned".

The count is the whole transparency report: a thread with "41 Hidden by acme.com" says what it
needs to. No log screen, no badge, no explanation.

### 3.5 Nobody learns who the owner is

Owner, 2026-12-09: "the site comments should show no indication of who the owner is, ever."
A first draft marked the owner's comments and named the handle on the thread's first line.
Both are gone. The rule: **only the claiming account itself, and Plain's operator tools, can
tell that an account holds a claim.** Every act is the site's: "Hidden by nytimes.com".

Each way it could leak, and how it is closed:

| Channel | Closed by |
|---|---|
| The owner's comments | Drawn, ordered and answered exactly as anyone's. No mark, no field |
| Answers to other clients | No route returns a holder, an actor or an `is_owner`. `read` says `claimed: true` and nothing about who. Hidden and pinned comments carry no "by whom" and no time of the act |
| Answers to the owner | The read routes take no account (comments §5), so the owner's phone gets the same bytes as everyone's. What it may do comes from its own `GET /v1/sites/claims`, which only it can call |
| Timing and shape | A hide or pin by a non-holder is `403` to that caller alone. No public answer changes shape or speed with who asks, since none knows who asks |
| The DNS record | Names nobody; the token is random and stored only on the server |
| A rival's claim screen | "Someone else manages this site." and the start of the record to delete. Never a handle |
| Pushes and notices (found, gone, replaced, ended) | To the claimant's own devices only. Their text names the host, never an account |
| Passport | Sites is a row in the account's own Passport. Nothing about claims is in the profile friends see, in Add Friends, or in any card |
| The log, and "by" on a hide | In the database, read only by `plain-server` |
| Reports | A holder's report is marked as such in Plain's queue only |
| Send to Someone | The message names no account. But whoever receives it knows who sent it, by whatever carried it (Messages, mail): that is the claimant telling one person, by choice, and outside what Plain can keep. Sent through Plain's Messages it is an ordinary encrypted message |
| A ban or a deleted account | The claim ends when the account does. Someone watching both a handle's comments and a thread's first line could connect the two moments. Not closed |
| Co-moderators (later) | An invitation tells the invited person who holds the site. To be weighed when that step is designed |
| `plainbrowser.com/site` | Says what a record gives. It looks nothing up |

**What cannot be closed, stated once:** an owner who pins their own comment, or hides the
replies to their own comment, invites a guess. It is a guess: any comment can be pinned or
hidden. Plain adds no rule against it.

**Speaking as the site** ("nytimes.com" as the author of a comment) is out of scope. If it is
ever wanted it is its own design: a post with the host as its author and no account shown.

## 4. The flow

For a shop owner with a phone who has never heard the word DNS. Rules kept: one sentence a
screen, no tips, the app finds the result by itself, options on the thing they act on, no
dashboard.

### 4.1 Where it starts

- **The Site Comments sheet's header gets a menu** (`ellipsis`, 44 pt, leading of Done). For
  everyone it holds one item: **This Is My Site**. It is the only item until a claim exists; a
  menu with one rare item is the quietest honest place for it, on the thing it acts on.
- Signed out: the tap opens the Passport screen and continues after sign-in, as Reply does.
- **From outside Plain:** `plainbrowser.com/support` gains "Own a site? Manage its comments in
  Plain." and the link `https://plainbrowser.com/site#<host>`, which opens the same screen in the
  app (the host in the fragment, as `/c#`; the app turns whatever is there into the thread key,
  `www.` folded, or shows "This site can't be claimed."). In a browser, `plainbrowser.com/site`
  is one static page for the person asked to add a record: what the record is, what it lets its
  holder do, and how to undo it (delete the record). It never says who holds a site. The line in the privacy text that says a site's owner
  can ask Plain to turn comments off points there too. Writing to Plain still works.
- **Passport gets a row, "Sites"**, only once the account has a claim (valued "nytimes.com", or
  "3"). It lists the account's claims with their state; a tap opens that site's screen below.
  Claims live on the server, so a new phone has them.
- Never in Settings: it is not a preference.

### 4.2 Screen 1: the record

A form sheet (as Report), title "Your Site", the host under it.

```
Your Site
nytimes.com                                             Done

Add this record where nytimes.com's domain is
managed. Plain will find it.

  Type      TXT                                   [copy]
  Name      _plain                                [copy]
  Value     plain-site=k7f3m2qx9d4hvw8z…          [copy]

  [ Send to Someone ]

  ◌  Waiting for the record.
```

- **The sentence** is the same for everyone in phase 1. Step 10 names the provider ("Add this
  record at GoDaddy, where nytimes.com's domain is managed.") from one name-server lookup.
- **Three rows, each copies on a tap** (`doc.on.doc`; the toast "Copied"). Name shows the short
  form most panels want: the name relative to the registrable domain, from the Public Suffix
  List (`_plain` for `nytimes.com`, `_plain.blog` for `blog.example.com`). Round 3 cut the SOA
  lookup that found a subdomain's own zone: it is rare, and the row's menu always offers Copy
  Full Name (`_plain.blog.example.com`). The value is shown whole, on two lines if it must, so it
  can be typed into a laptop.
- **Send to Someone** opens the share sheet with plain text, for the person who holds the DNS:

  ```
  Please add this DNS record for nytimes.com.
  Type: TXT
  Name: _plain (full name: _plain.nytimes.com)
  Value: plain-site=k7f3m2qx9d4hvw8zr5tn6pb1cy0jgsae
  Add it by Dec 16. It lets me manage nytimes.com's comments in the Plain browser.
  https://plainbrowser.com/site
  ```

  The last lines are there for the reader's protection: what the record gives, and where to
  read more. No account is named (§3.5).
- **The status line** is the only thing that changes: a quiet spinner and "Waiting for the
  record."
- No Verify button. The app asks the server to look when the screen comes back to the front,
  and each minute for 5 minutes while it stays open after a copy or a send (§9.1 L7 to L9 bound
  it); the server looks by itself for 7 days (§2.5). Done closes the sheet; the claim goes on.
- **Opening the screen makes the claim** (the record needs its token). The server's first look
  is 15 minutes later. A claim nobody completes ends after 7 days and is deleted 30 days after
  that, with its log; Stop Managing deletes it at once. Either way it did nothing.

### 4.3 How they know it worked

- On the screen: the spinner draws into `checkmark.circle.fill` (accent, `Motion.quick`), the
  line reads "nytimes.com is yours to manage.", haptic `success`. The record rows stay (it must
  stay in place), under one footer: "Keep the record. Plain checks it every day."
- Away from the app: one push, "nytimes.com is yours to manage." A tap opens the site's thread.
  Without notification permission, the Passport's Sites row shows it.
- Then Done, and the thread is where everything is.

### 4.4 When it does not work

The status line says what is wrong, in one sentence, from what the server saw in its one
lookup. The wrong-name and doubled-name rows need two more lookups and come with step 10.

| The server saw | The line |
|---|---|
| Nothing yet | "Waiting for the record." (after an hour: "Still waiting. New records can take a day.") |
| Step 10: the value at `<host>` itself, or at `_plain.www.<host>` | "The record is at the wrong name. Its name is _plain." (always the short name the screen shows) |
| Step 10: the value at `<short name>.<registrable domain>` appended again (the panel added the domain) | "The record's name is doubled. Enter only _plain." (the short name shown on the screen) |
| TXT at `_plain` without this claim's value, at two resolvers (`wrong_value`) | "The record's value doesn't match. Copy it again." |
| A CNAME | "_plain points somewhere else. Remove that, then add the TXT record." |
| Resolvers fail | "Plain can't read nytimes.com's records right now." |
| 7 days passed | "Plain stopped looking." with **Start Again** (a new claim, a new value) |
| Another account holds it, this record confirmed | "Someone else manages this site. Delete their record and keep yours. nytimes.com is yours a day later." Then the holder's whole value as a row, copyable (round 3: a prefix could match a third claim's). Never who |
| A public suffix, a denied host or a name too long (before any record is shown) | "This site can't be claimed." |
| The daily limit on new claims | "You can add another site tomorrow." |
| Too many unfinished claims, or 20 sites held | "Finish or remove a site first." (the Passport's Sites list is where) |
| The server's own ceiling | "Plain can't take new sites right now." |
| Offline | "You're offline." |

Later, on the same screen:

| State | The line |
|---|---|
| Paused | `exclamationmark.circle` "Plain can't find the record. Put it back by Dec 16 to keep nytimes.com." The rows show the same record |
| Ended | "You no longer manage nytimes.com." with Start Again |

The screen's `ellipsis` menu: **Stop Managing** (destructive; one confirmation, "Stop Managing
nytimes.com", since it undoes everything set).

### 4.5 Managing: in the thread, on the thing

No dashboard. The holder opens their site's comments like anyone, and three places gain items:

- **A comment's menu** (the long press and its `ellipsis`), after Reply: **Hide** (`eye.slash`)
  or **Unhide** (`eye`); **Pin** or **Unpin** (`pin`, top-level only). Hide plays the delete
  motion (the list closes over the row, `Motion.reflow`), haptic `close`, and the hidden row's
  count rolls. No confirmation.
- **The header's menu**, instead of This Is My Site: **Slow Mode** (a checkmark when on), **Turn
  Off Comments** (destructive; one confirmation, "Turn Off Comments for nytimes.com"), **Your
  Site** (opens §4.2's screen: the record, the state, Stop Managing).
- **The off state**, for the holder only, gains its one button: "This site's owner turned off
  Site Comments." **Turn On Comments**. Only when the holder's own setting is what keeps the
  thread off (`can_turn_on` in the claim). When Plain turned it off, or the host is on Plain's
  opt-out list, the holder sees what everyone sees and no button: a button that could not
  reopen the thread would be a lie.
- The holder's own comments look like anyone's (§3.5). The composer, likes, replies and reports
  work as for everyone.
- **The hidden view** (everyone): a tap on "3 Hidden by nytimes.com" pushes a list inside the
  sheet, titled "Hidden by nytimes.com", the same rows. For the holder each has Unhide.

VoiceOver: the hidden row "3 comments hidden by
nytimes.com, button"; the status line is a live region.

### 4.6 Strings, all new

| Where | Text |
|---|---|
| Header menu | "This Is My Site", "Slow Mode", "Turn Off Comments", "Your Site" |
| Claim screen | "Your Site", "Add this record at GoDaddy, where nytimes.com's domain is managed. Plain will find it.", "Add this record where nytimes.com's domain is managed. Plain will find it.", "Type", "Name", "Value", "Copy Full Name", "Send to Someone", "Copied", "Keep the record. Plain checks it every day.", "Stop Managing", "Start Again" |
| Status | The lines of §4.3 and §4.4 |
| Thread | "nytimes.com can hide comments.", "1 Hidden by nytimes.com", "3 Hidden by nytimes.com", "Hidden by nytimes.com" |
| Comment menu | "Hide", "Unhide", "Pin", "Unpin" |
| Off state | "Turn On Comments" |
| Confirmations | "Turn Off Comments for nytimes.com", "Stop Managing nytimes.com" |
| Passport | "Sites" |
| Pushes | "nytimes.com is yours to manage.", "Plain can't find nytimes.com's record.", "You no longer manage nytimes.com." |
| Toasts | "Couldn't hide.", "Couldn't pin.", "Couldn't change that." |

Signposts: `claim.open` (tap to the record on screen), `claim.check`, `comments.hide`,
`comments.pin`, `comments.hidden` (tap to the hidden list). Fixed choices, each with its reason:
the 7 days, 24 hours, 30 s, and the provider table's version.

## 5. Server design

Same Go binary and Postgres. New package `server/internal/claims`; `comments` asks it two
questions (who holds a host, is a comment hidden) and nothing else. No new module: DNS messages
from `x/net/dns/dnsmessage`, the suffix list from `x/net/publicsuffix`.

### 5.1 Tables

Phase 1 (§7) adds only what the claim's life needs. Columns for hides, the pin and the owner's
mode arrive with the steps that use them (round 3: no scaffolding for later powers). Every time
in a query is the server's injected clock passed in as a parameter, never SQL `now()`, so the
tests move it.

```sql
-- The switch (§7), on the settings singleton row; the migration sets it off.
ALTER TABLE settings ADD COLUMN claims_mode text NOT NULL DEFAULT 'off'
    CHECK (claims_mode IN ('off', 'staff', 'on'));
ALTER TABLE settings ADD COLUMN claims_push_at timestamptz;  -- "New site claim", 1 an hour

CREATE TABLE site_claims (
  id              uuid PRIMARY KEY,
  host            text NOT NULL,             -- the thread key (comments §4)
  account_id      uuid,                      -- no foreign key, as the comment tables; null once
                                             -- the account is deleted (ended claims only)
  record_value    text,                      -- 'plain-site=<token>'; null with the account
  state           text NOT NULL CHECK (state IN ('pending','waiting','active','paused','ended')),
  end_reason      text CHECK (end_reason IN ('released','expired','lapsed','replaced','revoked',
                                             'denied','account_deleted','banned')),
  problem         text,                      -- the last look's diagnosis (§4.4)
  created_at      timestamptz NOT NULL,
  expires_at      timestamptz,               -- pending and waiting: ends 'expired' here
  active_at       timestamptz,               -- became the holder
  confirmed_until timestamptz,               -- powers and `claimed`
  effects_until   timestamptz,               -- settings; ends 'lapsed' here
  replace_after   timestamptz,               -- paused with a confirmed rival (§2.6)
  looked_at       timestamptz,               -- the last "look now", for the 30 s cooldown
  ended_at        timestamptz
);
CREATE UNIQUE INDEX site_claims_holder ON site_claims (host) WHERE state IN ('active','paused');
CREATE UNIQUE INDEX site_claims_open   ON site_claims (host, account_id) WHERE state <> 'ended';
CREATE INDEX site_claims_account ON site_claims (account_id) WHERE state <> 'ended';
CREATE INDEX site_claims_value   ON site_claims (host, record_value) WHERE state <> 'ended';
CREATE INDEX site_claims_expiry  ON site_claims (expires_at) WHERE state IN ('pending','waiting');
CREATE INDEX site_claims_effects ON site_claims (effects_until) WHERE state IN ('active','paused');

-- One row per host with a live claim: its schedule.
CREATE TABLE site_claim_hosts (
  host         text PRIMARY KEY,
  next_check   timestamptz NOT NULL,
  held_until   timestamptz,                  -- the holder's confirmed_until, for the job's order
  leased_until timestamptz,                  -- a check of this host is running until then
  lease_seq    bigint NOT NULL DEFAULT 0,    -- which check owns the lease
  checked_at   timestamptz,
  retry_day    date,                         -- unknown answers: at most 4 retries a day
  retries      integer NOT NULL DEFAULT 0
);
CREATE INDEX site_claim_hosts_due ON site_claim_hosts (next_check);

CREATE TABLE site_claim_log (
  id          bigserial PRIMARY KEY,
  at          timestamptz NOT NULL,
  claim_id    uuid NOT NULL,
  host        text NOT NULL,
  actor       uuid,                          -- null: the job or plain-server
  action      text NOT NULL,                 -- started | active | waiting | pending | paused |
                                             -- resumed | ended (later: hide, unhide, pin, unpin, mode)
  detail      text                           -- end reason; each resolver's answer as one word
                                             -- (found, absent, alias, broken) and the AD bit;
                                             -- never a record's value
);
CREATE INDEX site_claim_log_host ON site_claim_log (host, id);
CREATE INDEX site_claim_log_at   ON site_claim_log (at);

-- Plain's denied list. account_id null: nobody may claim the host (and, unless exact, any host
-- under it). account_id set: that account may not claim that host (after a revoke).
CREATE TABLE site_claim_denied (
  host        text NOT NULL,
  account_id  uuid,
  exact       boolean NOT NULL DEFAULT false,
  note        text,
  at          timestamptz NOT NULL
);
CREATE UNIQUE INDEX site_claim_denied_key ON site_claim_denied
  (host, coalesce(account_id, '00000000-0000-0000-0000-000000000000'));
```

The daily resolver budget and the per-account limits use moderation §4.2's `rate_counters`
(§9.1), so no table is added for them. Step 6 adds `site_claim_hides` and the `pinned` and
`owner_mode` columns; step 8 adds `claims_powers`.

`comment_hosts`, `comment_optouts` and `settings.comments_mode` stay Plain's own and are not
written by any claim route.

### 5.2 The visibility rule, extended (step 6 on)

Comments §11's one rule gains one clause and one mode source:

- **`claimed`** (the thread's first line) is public only while a claim is `active` and
  `now < confirmed_until`, the hide power is on, and the reader's build knows the hidden view.
  A paused claim reads as unclaimed (§3.4), even while its settings still apply.
- **A claim's settings apply** (hides, pin, mode) while it is not ended,
  `now < effects_until`, `claims_mode` is not `off`, and the power that made them is on. **Its
  powers** need `active` and `now < confirmed_until`. These are conditions in every query that
  uses them (the hide join goes through the claim's row), so a late job changes nothing.
- **Hidden entries, exactly** (review round 3). A comment is *hidden* when it has a hide row
  whose claim's settings apply. The hidden list holds every readable hidden comment whose root
  is not itself hidden: hidden top-level comments, and hidden replies under visible roots (with
  their parent). A reply under a hidden root never has an entry of its own: it is read inside
  that root, through `replies` with `hidden: true`, which returns **every** readable reply of a
  hidden root, each with `hidden: true` when it has its own hide. `hidden_count` is the number of
  entries, by the same rule. All of it is read in one statement, as `threadSelect` does today.
- **A hidden top-level comment its author then deletes** stays in the hidden list as "Deleted
  comment" with its replies. One that Plain removes, or whose author is banned, takes its
  sub-thread out everywhere, as today.
- `read`, `replies`, `get` and the index leave hidden comments out. `one` returns a hidden
  comment with `hidden: true`, so a card sent in Messages still opens it, in the hidden view.
- **Replies, likes and reports work on hidden comments as on any other.** A hide never touches
  the comment's row: not its state, `expires_at`, `last_reply_at`, `like_count` or
  `reply_count`. So a hidden thread lives and expires exactly as it would have.
- **Counts.** `comments.reply_count` keeps its one meaning and is never changed by a hide. The
  count a reader is shown is that number minus the root's hidden replies that are visible by the
  same rule, one indexed subquery.
- **Mode.** Today's precedence is `global_off`, `opted_out`, `off`, `read_only`, `slow`, `open`.
  The holder's `owner_mode` joins it while the claim's settings apply, **below every switch of
  Plain's**: then the holder's `off`, answered as `opted_out` with `by_owner: true`, then `slow`
  (either's), `open`. When both closed a thread the answer is Plain's, and the holder gets no
  Turn On button (`can_turn_on` false). Every route applies the effective mode.
- **An opted-out host that gets claimed stays opted out.** No claim touches `comment_optouts`.

**Old apps** (told apart by the build in `Plain-Client`, `ios/<build>/<protocol>`) get the
thread as if nothing were hidden. Each capability has one build threshold per platform, a
constant on the server set when that app step ships, and `android` has none until it exists:
below it, no `claimed`, `hidden_count` or `pinned`, hidden comments in place, the owner's Off
and Slow as `opted_out` and `slow`. Tests cover the build below, at and above every threshold.

### 5.3 Routes

All new routes need a bound session except the reads. Hosts go in bodies, never in paths, as
comments §5 requires. With `claims_mode` `off` every route below answers `404 not_found`; with
`staff`, starting a claim is `404` for an account that is not in `moderators`.

**Phase 1:**

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `POST /v1/sites/claims` | bound | `host` (a thread key; anything else `400 bad_host`) | `201`, or `200` with the account's open claim for the host if there is one: the claim (below). `403 not_claimable` (§2.1, or denied); `429 rate_limited` with `limit`: `daily`, `open`, `held` or `server` |
| `GET /v1/sites/claims` | bound | | `200` `{claims}`: the account's claims that are not ended, and those ended in the last 30 days |
| `POST /v1/sites/claims/{id}/check` | bound, the claimant | | `200` the claim after one look now. Over a limit, during the cooldown, or while the job holds the host's lease: `200` the claim as it stands, never an error |
| `DELETE /v1/sites/claims/{id}` | bound, the claimant | | `204`. A holder ends `released`; a pending or waiting claim is deleted outright; an ended one is left as it is |

The claim: `{id, host, state, record: {type, name, full_name, value}, problem?, expires_at?,
paused_until?, end_reason?, other?: {value}}`. `name` is the short name (§4.2), `expires_at` the
deadline of a pending or waiting claim, `paused_until` a paused claim's `effects_until`,
`other.value` the holder's whole value, for a waiting claim only. `problem`: `none_yet`,
`wrong_value`, `alias`, `unreadable`. Times are Unix milliseconds, as everywhere.

**Later steps** (6, 8, 9): `PUT /v1/sites/claims/{id}/mode`; `PUT` / `DELETE
/v1/comments/{id}/hide` and `/pin`; `POST /v1/comments/hidden`; `replies` with `hidden: true`.
Their preconditions, fixed in round 3: the holder check comes first (`403` for anyone else).
**Hide** and **Pin** need a `visible`, readable comment (`404` otherwise; Pin also top-level and
not hidden). **Unhide** and **Unpin** remove the hide or the pin whatever the comment's state now
is (a deleted root can be unhidden). Repeats change nothing. Mode changes count per host across
claims (§9.1), Stop Managing included.

**Locks, one order for everything:** `accounts` row (bans and deletes only, as today), then
`account_guard` rows in ascending account id, then `rate_counters`, then `comments` rows (roots
before replies, ascending id), then the `site_claim_hosts` row, then `site_claims` rows in
ascending id, then hide rows.

- A route takes the caller's guard, then the host row, then the claims.
- The job decides without locks which account (at most one per check) would become active,
  then takes that account's guard, the host row and the claims, and decides again under them.
  If the answer changed, it activates nobody this time and looks again at once.
- Ending a claim takes no comment lock: a hide never changed a comment's row.
- Nothing holds a row lock or a connection while it waits on the network.

### 5.4 The job

`check_site_claims` runs on the runner's 60-second tick, at most 20 seconds a run (§2.5). Per
host answer, in one transaction: lock the host row and confirm the lease; load the holder, the
waiting claims and the claims whose value was found; apply §9.2 (clock events first); write the
log rows; queue the pushes; set `next_check` from §2.5's table, with the jitter; clear the
lease. The jitter and the token come from injected sources, so tests fix both.

`sweep_site_claims`, daily: deletes ended claims that never held the thread 30 days after they
ended, all other ended claims 400 days after; every log row older than 400 days; host rows
without a live claim. The log holds only real changes.

Delete Account ends the account's claims (`account_deleted`) and, in the same transaction,
clears what names the account: `account_id` and `record_value` on its claim rows, `actor` in
its log rows. A ban ends the claims (`banned`) and keeps the account id, as the ban's own
record does. Both run inside auth's transactions, after auth's own locks.

Pushes go to the claimant's devices only, through `push_jobs`, and only while `claims_mode` is
not `off`: "nytimes.com is yours to manage." (active), "Plain can't find nytimes.com's record."
(paused), "You no longer manage nytimes.com." (lapsed, replaced, revoked, denied). And "New site
claim" to Plain's owner. Nothing is queued for what happened while the switch was off.

Health: the job joins the runner's health check; `plain-server status` shows the hosts overdue
by more than a day.

### 5.5 What the public sees

- That a host is claimed: the thread's first line. **Never by whom** (§3.5).
- How many comments its owner hid, and the comments themselves.
- The pin.
- **Not** public: pending and waiting claims (nobody learns who is trying), the log, the times of
  checks, the record's value (it is in public DNS anyway, and useless to others).

### 5.6 Cost

One lookup is one small HTTPS request on a kept-alive connection: about 1 KB both ways.

| | 1,000 claimed hosts | 100,000 claimed hosts |
|---|---|---|
| Daily checks of active claims (3 requests each) | 3,000 | 300,000 |
| Pending claims (say 20 or 2,000 new a day, about 50 checks each over a week, 3 requests each) | 3,000 | 300,000 |
| **Requests a day** | **about 6,000** | **about 600,000 (7 a second)** |
| Egress a month, at 1 KB each | 0.2 GB | 18 GB |
| Egress cost, at Railway's $0.05 per GB (docs read 2026-12-09) | $0.01 | about $0.90 |
| Database | 1,000 small updates a day | 100,000 a day, about 1 a second |
| CPU and memory | not measurable | a few percent of one vCPU for TLS and parsing; no new instance |

These are estimates, to be measured in step 2 (the database row is a floor: the first re-checks,
retries and log rows add to it). The hard ceiling of 350,000 checks, 1,050,000 requests, a day
(§9.1 L19) bounds egress at about $1.60 a month whatever anyone does, and new claims are refused
before the held hosts outgrow it (L4). Nothing else is bought: no resolver service, no second
region, no queue. The public resolvers ask for nothing at this volume; a `429` from one counts
as `broken` and backs that resolver off for 10 minutes. If one of the three ever limits Plain,
the fallback is a fourth public resolver, not a looser quorum.

### 5.7 Privacy policy and terms: the sentences

**Privacy, in the Site Comments paragraph** (replacing its last sentence, "A site's owner can ask
Plain to turn Site Comments off for the site."):

> A site's owner can manage its comments: they prove the site is theirs by adding a record to its
> domain, and can then hide comments, pin one, slow the thread or turn it off. A comment the
> owner hides is not deleted: anyone can still open it under "Hidden by" the site. The owner sees
> what everyone sees, your handle and your comment, and nothing else: not who you are, not who
> reported a comment, not who read the thread. If you claim a site, Plain's server keeps the
> site's name with your account, the record's value, when Plain last found it, and a list of what
> you hid, pinned or switched. Plain shows nobody which account manages a site: not in its
> comments, not to other people who claim it, and the record itself names nobody. Someone who
> follows both your comments and a site's thread could still guess, for example when both change
> at the same moment. When you stop managing a site, what you set is undone; Plain keeps the claim
> and the list of what was done for up to 400 days, for disputes, and removes your account from
> them when you delete your account.

**Privacy, in "Who else handles it":**

> To check a site's record, Plain's server asks three public DNS services (Cloudflare, Google and
> Quad9) for it by the site's name. They see the site's name and the record, which names nobody: never an
> account and never anything about a reader.

**Terms, a new section after "If you see it":**

> ## If you own a site
>
> - You can claim your site's comments in Plain by adding a record to its domain. Claim only
>   sites you control. The record must stay in place; when Plain no longer finds it, the claim
>   ends.
> - Claiming a site lets you hide comments, pin one, slow the thread or turn it off. It does not
>   make the comments yours: they stay public comments from people who use Plain, and Plain
>   decides what is removed.
> - Do not use these controls to harass anyone. Plain
>   may end a claim at any time.
> - You still write to Plain's rules, and your comments can be reported like anyone's.

**Terms, "If you see it", one sentence added to the first bullet:** "On a site its owner manages,
the owner can hide a comment; Report still goes to Plain."

### 5.8 App Review

- **1.2 stays met by Plain alone.** The filter, Report on every comment, Block, the 24-hour
  answer and the published contact are unchanged and do not depend on any site owner. Owners add
  a layer; no thread is ever left to them.
- An owner cannot switch off Report or Block, cannot see reports, and is reportable.
- Hiding is not removal, so "the developer acts on objectionable content" is never delegated.
- Review notes gain one paragraph: what a claim is, that `plainbrowser.com` is claimed by the
  seeded review account so the reviewer can see Hide, the hidden row and Turn Off without a
  domain of their own.
- **The DSA** (lawyer's read, with comments §10's list): a hide restricts visibility, so Art. 17
  may ask for a statement to the author. The hidden view shows the author that the site's owner
  hid the comment; whether that is enough, and whether a site owner's hide is Plain's decision
  at all, is for the lawyer.

## 6. Threat model

| # | Threat | Outcome in this design |
|---|---|---|
| 1 | Claim a site by copying its published record | Fails: the value holds a token made for the other account |
| 2 | Start a claim for a victim's site and ask its IT desk to "add this record" | Possible, as with every DNS proof. Softened: the message links a page that says what the record gives; the thread says the site is claimed; Plain's owner gets a push per new claim; the real owner deletes the record or writes to Plain; everything done is undone; a revoked account cannot claim that host again. Since nobody is named (§3.5), the real owner cannot see who it was; Plain can |
| 3 | Take over a dangling subdomain (a dead CNAME target) and claim its thread | Fails: serving the host does not publish `_plain.<host>` |
| 4 | A subdomain delegated (NS) or aliased to an expired domain, re-registered | Succeeds: the attacker now answers all DNS for that name and runs the site itself. Out of scope; the claim is the smallest of that site's problems. Ends when the DNS is fixed |
| 5 | A wildcard CNAME to someone else's zone answers `_plain.<host>` | Fails: an answer with a CNAME is never accepted |
| 6 | A wildcard TXT | No effect: only the exact value counts, and it is for one host |
| 7 | A shared DNS service where anyone adds names under one domain | The service's name and everything under it is on the denied list, or the name is a public suffix. A service not yet on the list is the same exposure ACME has; found cases go on the list, which ends their claims |
| 8 | Poison or hijack the path of one resolver | Fails: two must agree. Signed zones fail closed at all three |
| 9 | Hijack the site's name servers' addresses for a while (BGP) | Can win a claim while it lasts. The checks 1 and 13 hours after activation and the daily checks end it; what it did is undone. Not defended further |
| 10 | Temporary access to the zone (a contractor, a stolen login) | Holds the claim while the record stays. The thread says the site is claimed and the record is in the zone. The owner deletes it. Out of scope to prevent |
| 11 | A former employee's account holds the claim | The company deletes the record: paused usually within a day and a half (§2.6). A colleague's record replaces it in a day |
| 12 | The domain expires and someone else registers it | The old record is not in the new zone: paused usually within a day and a half, ended 7 days after the last confirmation, or replaced 24 h after the new owner's record is confirmed |
| 13 | The domain is sold with its zone file intact | The old holder stays until the new owner deletes the record. The thread says it is claimed; the claim screen tells the new owner what to delete |
| 14 | Keep powers after losing the domain by making DNS fail, by a long cache, by one friendly resolver, or because Plain's job is late | The lease: powers need a confirmation by two resolvers in the last 72 hours, checked by the clock on every use. One resolver alone renews nothing. Settings have their own clock, 7 days from the last confirmation |
| 15 | Keep a thread off or comments hidden after losing the domain | At most 7 days after the last confirmation, by the clock; about a day after the new owner's record is confirmed while the old one is gone (§2.6). From the deletion itself Plain promises no exact number (caches, old name servers). Then undone, and never applied again |
| 16 | An owner hides all criticism | Possible, and shown: the count on the first screen, every comment a tap away |
| 17 | An owner pins a scam link | Reportable; Plain removes and can revoke. Links follow the same rules as everyone's (2 links, blocked hosts, no links in the first week). The owner has no mark to lend a comment weight |
| 18 | An owner learns who a commenter or reporter is | Nothing in any answer goes beyond what a signed-out reader gets. No report data reaches an owner, in any version (§3.2) |
| 19 | An owner targets one person | Hide All (later) only demotes. Harassment is rule 3: Plain revokes the claim, and that account cannot claim the host again |
| 20 | Hide and unhide in a loop to make noise or load | 120 actions an hour per claim; no push is sent for a hide |
| 21 | Make the server look up a great many names | 3 starts a day per account, 5 open; one check per host whatever the number of claimants; 1,000,000 requests a day for the whole server; held claims' checks go first; new claims refused before the held ones outgrow the budget; every owner action and mode change is limited, and the log is capped and expires |
| 22 | Make the server connect somewhere it should not | It connects to three fixed resolver names only. The answers are data, never followed |
| 23 | Slow name servers to tie up the job | 3 s per request; separate lanes for held and pending hosts; one check per zone (or registrable domain) at a time; a `broken` host waits 15 to 90 minutes, at most 4 retries a day |
| 24 | Fill a host with waiting claims to block the real owner | Waiting claims block nobody: the holder is whoever's record stands when the other's is gone. A waiting claim needs a record in the zone, so only the zone's writer can make one |
| 25 | Learn who is trying to claim a site | Pending and waiting claims are not public, and the record names nobody |
| 26 | Steal the holder's Plain account | The thief holds the claim. Passkeys and Sign in with Apple; the record's removal ends it from the site's side |
| 27 | Plain's database is read | Tokens are public values. The link between an account and a site is the one private thing the claim tables hold (§3.5); it is protected as the rest of the database is, and cleared at Delete Account |
| 28 | A reader or another client learns which account owns a site | No answer, push, record or screen carries it (§3.5's table). Left: a guess from an owner pinning or protecting their own comment |

**Out of scope, on purpose:**

- Who legally owns a domain. Plain checks who can write its DNS today.
- The registrar or DNS account's security, and routing attacks that fool two resolver operators.
- A proof without DNS (the file, §2.4), until the owner asks for it.
- One claim for many hosts, organization accounts, several owners with equal rights.
- Threads for paths (`medium.com/@ana`): there is no such thread.
- Any numbers for owners: readers, views, where people come from. Plain has none to give.
- An owner's own word filter, link rules or approval queue.
- A website or dashboard for owners. Everything is in the app.
- Android.

## 7. Build plan

**The rule for every step: the server goes first, behind a switch, and an app that is already
on someone's phone never sees a difference.**

- **The switch** is `settings.claims_mode`: `off` (the default the migration sets), `staff`,
  `on`. `plain-server claims mode off|staff|on` changes it.
  - `off`: every route this design adds answers `404 not_found`; `read` and the other comment
    routes answer byte for byte as today; stored claims apply nothing. The job keeps checking
    hosts that have a holder, quietly: renewals, pauses and the clock's ends still happen, so
    leases are not all dead when the switch goes back on; nobody becomes active, and no push is
    queued. The mode is read again in the transaction that applies a check. A shipped app shows
    the claim screen's "Plain can't take new sites right now." Turning the switch off is the kill
    switch.
  - `staff`: only accounts in `moderators` may start a claim. Claims made before keep going.
  - `on`: for everyone.
- **Each power has its own switch** from step 6 on: `settings.claims_powers`, a set of `hide`,
  `mode`, `pin`. A power's routes answer `404` and its effects are not applied until it is in
  the set. No exception for staff (round 3: anonymous reads cannot tell staff apart); testing in
  production is done with `claims_mode` at `staff`, where only staff hold claims at all.
- **Old builds keep working at every step**, by three rules the tests hold:
  1. Nothing is ever removed from or renamed in an answer an old build reads. The existing
     fixtures `comment-read-response.json` and `comment-one-response.json` must still decode,
     and with the switch `off` a recorded 1.0 request gets today's answer.
  2. New behaviour is given only to a build that says it understands it: one build threshold
     per capability and platform (§5.2).
  3. The server step lands, runs in production with the switch at `off`, then at `staff`, before
     the app step that uses it ships.

**Phase 1 is steps 1, 2, 3 and 5** (round 3): a person can prove a site and see that it is
theirs. **Nothing public changes in phase 1**: no `claimed` line, no power. The public line
"nytimes.com can hide comments." waits for Hide (steps 6 and 7), so it is never untrue.

| # | Step | Where | Switch when it lands | An old build sees | Tests (failing first where practical) |
|---|---|---|---|---|---|
| 1 | **Rules, pure.** Claimable hosts, the record's name, the value, the answer classifier, the majority | Server | none needed: no route | Nothing | §9.3 rows E1 to E26 |
| 2 | **The resolver client and the check.** DoH wire format to three resolvers behind an interface | Server | none needed. `plain-server claims probe <host>` | Nothing | §9.3 rows R1 to R7, with a fake transport. One live run of `probe` by hand, never in CI |
| 3 | **Claims on the server.** The migration, the four routes, the job, §9.2, the log, pushes, `plain-server claims …`, Delete Account and ban | Server | `off`, then `staff`: Plain claims `plainbrowser.com` with `curl` | Nothing: no comment answer changes | §9.3 rows S1 to S40 and L1 to L12 |
| 5 | **The claim in the app.** This Is My Site in the header menu, the claim screen, its lines, Send to Someone, the Passport's Sites row, the `/site#` link | App | `staff` until the build is in TestFlight, then `on` | Nothing new | `SiteCommentRules` rows; a scripted client for every line of §4.3 and §4.4; signed out, then sign-in and cancel; `matrix.sh --quick` with the record on screen (SE, large text); VoiceOver order |
| 6 | **Hide, on the server**, with `claimed` in `read`. The hides table, §5.2's predicates, `hidden_count`, the hidden list, `replies` with `hidden`, the hide routes; `claims_powers` | Server | `on`; `hide` not in `claims_powers`, then in | The whole thread, nothing hidden | Hidden roots and replies leave `read`, `replies`, `get` and the index for a new build and stay for an old one; nested hides (a hidden reply under a hidden root) appear once; the shown count subtracts and the stored one never moves; unhide of a deleted root; a non-holder, a paused claim, a waiting claim and an expired lease are refused; ending a claim returns every comment and takes no comment lock (a hide racing an end, driven by barriers); **no answer to another account carries an ownership field, and `read` is byte-identical for the holder and a stranger** (normal author fields of the holder's own comments are allowed) |
| 7 | **Hide, in the app.** Hide and Unhide, the hidden row and view, the claimed first line | App | `on` | Unchanged | The row's count, the view, replies inside it, the motion, Reduce Motion, the matrix rows |
| 8 | **Off and Slow, self-service.** `owner_mode`, the precedence, `can_turn_on`; the app's Slow Mode, Turn Off and Turn On; the support page and §5.7's text | Server, then app | `on` | An owner's Off as `opted_out`, Slow as `slow` | Every combination of Plain's and the owner's modes; a claim never touches `comment_optouts`; paused keeps the mode until `effects_until`, ended opens it; 6 changes a day per host |
| 9 | **Pin.** Server, then app | Server, then app | `on` | The pinned comment in its normal place | Pin moves with unpin, hide, removal, expiry and the claim's end |
| 10 | **The provider's name and its door** (§8 phase 1): one NS lookup of the registrable domain through the same resolvers; the doubled-name and wrong-name hints of §4.4 (two lookups at one resolver, inside a "look now", counted in its budget) | Server, then app | `on` | Nothing | The table's vectors; unknown falls back; a link is only ever one of the table's fixed `https` addresses |
| 11 | Later, each only if owners ask, each its own design first: one-tap add (§8.5); claims for hosts without DNS (`claims grant`); Hide All from a person; co-moderators; handing a claim to a colleague; the file proof (§2.4) | | | | |

Each server step is one deploy that can be undone by setting the switch back to `off`; no
migration here drops or rewrites a column.

## 8. Making the DNS step easy

Owner, 2026-12-09: "ensure to research the best way to implement the way users verify or check
the DNS records; there's some good integrations and I want to make it easy while keeping it all
secure all the time." Sources read on 2026-12-09; marks as in §1.

**The rule that keeps it secure: an integration only ever WRITES the record. The proof is
always Plain's server reading DNS (§2.5), the same for every path.** A provider saying "done"
proves nothing and is treated as "look now". And: **Plain never holds a DNS login, an API
token or standing access to anyone's zone.** Only a one-time write of this one record, approved
by the person at their own provider, is acceptable.

### 8.1 Domain Connect

An open protocol by which a service asks a DNS provider to add records it described beforehand
in a public template ([spec v2.3, 2025-03-02](https://github.com/Domain-Connect/spec/blob/master/Domain%20Connect%20Spec%20Draft.adoc) [V];
an IETF working group aims to submit it by 2026-12-31, [DCONN](https://datatracker.ietf.org/wg/dconn/about/) [V]).

- **Two flows.** Synchronous: the app opens one URL at the provider
  (`{urlSyncUX}/v2/domainTemplates/providers/{providerId}/services/{serviceId}/apply?domain=&host=&<variables>&redirect_uri=&state=&sig=&key=`);
  the person signs in there, sees the record, taps Connect; nothing is left behind.
  Asynchronous: OAuth, a token, later writes. Plain needs one write once: **synchronous only**.
  The async flow would give Plain a token, which the rule forbids.
- **Templates.** A JSON file in a public repository
  ([Domain-Connect/Templates](https://github.com/Domain-Connect/Templates) [V]) naming the
  records: here one TXT, host `_plain`, data `plain-site=%token%`. A pull request, checked by a
  linter; passing ones merge quickly. No fee, no rule against an individual; the `providerId`
  must be a domain the submitter owns (`plainbrowser.com`).
- **Each provider then takes templates in by itself**, and this is where it is slow:

  | Provider | Zones on its name servers ([2026-08-29](https://webhosting.today/2026/09/15/we-ranked-hosting-two-ways-we-resolved-108-godaddy-domains-96-point-at-amazon/) [V]) | Domain Connect, one-time flow | Getting a template in |
  |---|---|---|---|
  | GoDaddy | 73.1 M | Yes | Was closed to new templates in 2026-10; on 2026-12-08 a maintainer reports GoDaddy "is now onboarding almost all templates", automated. Secondhand ([issue 2151](https://github.com/Domain-Connect/Templates/issues/2151) [V]) |
  | Cloudflare | 49.8 M | Yes, signature always required | Merged PR, then an email with the template, the key's domain and a logo ([Cloudflare, 2026-09-23](https://developers.cloudflare.com/dns/reference/domain-connect/) [V]). It took in 46 % of templates merged since 2025-06 ([vendor blog, 2026-09-14](https://domainee.dev/blog/godaddy-domain-connect-2026) [V]) |
  | Namecheap | 11.7 M | **No** | Its API key covers the whole account [S] |
  | Hostinger | 10.0 M | **No** | |
  | Squarespace | 9.6 M `.com` as registrar | Implements it; served no third-party template in a 2026-11-20 probe ([vendor](https://dodomain.io/state-of-domain-connect) [V]) | No contact found |
  | IONOS | 6.0 M `.com` as registrar | Yes | Its contact "has not reached anyone" ([issue 3661, 2026-12-03](https://github.com/Domain-Connect/Templates/issues/3661) [V]) |
  | Vercel | small | Yes, signed, only for zones on Vercel's name servers | Email with the template and a short video ([Vercel, 2026-06-08](https://vercel.com/docs/domains/domain-connect) [V]) |
  | WordPress.com, Plesk, NameSilo, Simply.com, others | small | Yes | An email each; no process published ([providers](https://www.domainconnect.org/dns-providers) [V]) |
  | Porkbun | small | No, its own "DNS Connect": a signed request, sign-in with 2FA, a consent box, a 30-day undo link, "no standing access" | A reviewed application, no fee listed ([Porkbun](https://porkbun.com/llms/guides/connect-a-service-to-porkbun-dns) [V]) |
  | Wix, Route 53, Google Cloud DNS, Netlify | | **No** scoped one-time write found | |

  So a sole developer can get a template merged, and can expect Cloudflare and probably
  GoDaddy: by name-server share the two largest. Everyone else gets the manual path.
- **Signing.** A template with `syncPubKeyDomain` must be called with a signature: RSA-SHA256
  over the query string, the public key in a TXT record under that domain. Cloudflare and
  Vercel require it; the repository's rules ask for it always. Consequence: **Plain's server
  signs each link**; the app holds no key.
- **Finding the provider.** `TXT _domainconnect.<zone>` names the provider's API host; a
  `settings` call there returns the flow's address and a control-panel link.
- **What the person sees.** Their provider's sign-in, then a page naming the service and the
  record, Connect or Cancel.
- **What goes wrong** (spec, and the IETF review's
  [slides, 2025-10-05](https://datatracker.ietf.org/meeting/124/materials/slides-124-dconn-ietf-124-domain-connect-issue-summary-03) [V]):
  a link carries the variable, so **a link made for an attacker's token, sent to a site's
  admin, adds the attacker's record with one tap**; people do not read consent pages;
  `_domainconnect` can point anywhere; a return to the app says nothing about DNS.

### 8.2 One-time writes at single providers

Only the Domain Connect providers above and Porkbun have one. Cloudflare's OAuth lets a person
pick accounts, not zones or records ([2026-06-03](https://developers.cloudflare.com/changelog/post/2026-06-03-public-oauth-clients/) [V]);
GoDaddy's, Namecheap's and Netlify's APIs use account-wide keys; Route 53 can limit a policy to
one record, but the person must write the policy
([AWS](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/specifying-rrset-conditions.html) [V]).
**All of these would put a token for someone's DNS on Plain's server or phone. Rejected, for
good.**

### 8.3 Services that wrap it

| Service | What it does | Price | Verdict |
|---|---|---|---|
| Entri Connect | A modal that "logs in on their behalf" at 60+ providers and writes the records ([docs](https://developers.entri.com/connect/overview) [V]) | From $249 a month, no free tier ([pricing, 2026-12-07](https://www.entri.com/pricing) [V]) | **Rejected whatever the numbers.** It collects the person's "username and password, or a security token" for their registrar ([privacy policy, 2026-03-06](https://www.entri.com/legal/privacy-policy) [V]): exactly what the rule forbids, by a third party, in Plain's name. It may also remove conflicting records, and it fails on passkeys and security keys |
| DoDomain | Domain Connect and provider flows as a service; one-click on Cloudflare, GoDaddy, Porkbun, Vercel and a few more | Free to 50 a month, then $29 ([pricing](https://dodomain.io/pricing) [V]) | **Not now.** It reaches the same providers Plain can reach itself for nothing, and puts a company between Plain and every claim. Look again only if a provider will not take Plain's template but takes theirs |
| Domainee | DNS setup pages | Free to 20 domains | Same |

### 8.4 How others present the manual step

| Who | Finds the provider | Copy buttons | Checks by itself | What it says when it fails |
|---|---|---|---|---|
| Google Search Console | Lists some providers for a one-click start ([2019-09-03](https://developers.google.com/search/blog/2019/09/auto-dns-verification) [V]) | Yes | **No**: Verify | "record was not found", "did not match" ([help](https://support.google.com/webmasters/answer/9008080) [V]) |
| Bluesky | No | Yes; shows the full name the record should make | **No**: "Verify DNS Record" | "Wrong DID returned from server" ([source](https://raw.githubusercontent.com/bluesky-social/social-app/main/src/screens/Settings/components/ChangeHandleDialog.tsx) [V]) |
| Microsoft 365 | **Yes**, shows the registrar it found, opens its Domain Connect page ([2026-12-05](https://learn.microsoft.com/en-us/microsoft-365/admin/setup/add-domain) [V]) | Yes | No: Verify | |
| Resend | One-click for Cloudflare and a few ([2025-02-06](https://resend.com/changelog/new-domains-workflow) [V]) | Yes | **Yes, for 72 hours** after one press; then "Restart verification" ([docs](https://resend.com/docs/dashboard/domains/manage-domains) [V]) | Per-record states; wrong values underlined |
| Stripe | Links to six providers' guides | Yes | **Yes**, "up to 72 hours… Stripe lets you know", and keeps checking afterwards ([docs](https://docs.stripe.com/get-started/account/email-domain) [V]) | "names don't include your domain twice" |
| Vercel | No | Yes | Not documented | Strips the domain if the full name was entered ([2026-09-18](https://vercel.com/docs/domains/troubleshooting) [V]) |
| Cloudflare for SaaS | | Yes | Yes, minutes | "pending", then Active ([2026-06-20](https://developers.cloudflare.com/cloudflare-for-platforms/cloudflare-for-saas/domain-support/hostname-validation/pre-validation/) [V]) |

What nobody does, and Plain can: name the provider from the name servers **and** open its DNS
page, check with no button at all, and say which mistake was made. The mistakes every vendor's
help page lists are the ones §4.4 already detects: the doubled name
([Namecheap, 2025-04-14](https://www.namecheap.com/support/knowledgebase/article.aspx/317/2237/) [V],
Stripe, [SendGrid, 2026-07-23](https://www.twilio.com/docs/sendgrid/ui/account-and-settings/troubleshooting-sender-authentication) [V]),
the record at the root, quotes and cut values, a CNAME at the name, and one more: **the record
added at the registrar while the DNS is hosted elsewhere** (Resend). Naming the provider from
the name servers, not the registrar, is the cure for that one. Cloudflare's proxy does not
apply: TXT records are "always DNS-only" ([2026-04-21](https://developers.cloudflare.com/dns/proxy-status/) [V]).

**Provider names and doors** (name-server pattern, then the page to open):

| Provider | Name servers end in | Opens | Mark |
|---|---|---|---|
| GoDaddy | `domaincontrol.com` | `https://dcc.godaddy.com/control/portfolio` | [V] |
| Cloudflare | `ns.cloudflare.com` | `https://dash.cloudflare.com/?to=/:account/:zone/dns/records` (Cloudflare's own picker, then the records) | [V] |
| Namecheap | `registrar-servers.com` | Its domain list (Advanced DNS tab) | pattern [V], link [M] |
| Squarespace | `squarespacedns.com`; older ones `googledomains.com` | `https://account.squarespace.com/domains` | link [V], pattern [S] |
| Wix | `wixdns.net` | Its domains page | pattern [V] |
| Hostinger | `dns-parking.com` | | pattern [V] |
| Route 53 | `awsdns-` | | pattern [V] |
| Gandi, Bluehost | `gandi.net`, `bluehost.com` | | pattern [V] |
| IONOS, OVH, Hover, Porkbun, Name.com, DigitalOcean, Vercel, Netlify | | | [M], to be checked when built |

Patterns from [Heroku](https://help.heroku.com/N65VSK2Y/which-dns-provider-am-i-using) [V] and
[Namecheap, 2026-09-28](https://www.namecheap.com/support/knowledgebase/article.aspx/10837/93/how-to-find-your-domains-dns-provider/) [V].
No open list or library for this was found. The table lives on the server, so a changed link
is fixed without an app release.

### 8.5 Security, always

| Question | Answer |
|---|---|
| DNSSEC | All three resolvers validate: Cloudflare ("a DNSSEC-validating resolver", [2026-04-30](https://developers.cloudflare.com/1.1.1.1/faq/) [V]), Google (fails with SERVFAIL unless `CD` is set, [FAQ](https://developers.google.com/speed/public-dns/faq) [V]), Quad9 on every address [V]. So for a signed zone a forged answer never reaches Plain as data; no rule of Plain's is needed on top. The `AD` bit is stored in the log. About 5 % of domains are signed (97 % of Squarespace's, 2.3 % of Cloudflare's, 0.3 % of GoDaddy's; [CircleID, 2026-11-16](https://circleid.com/posts/how-dns-hosting-defaults-shape-dnssec-adoption) [V]) |
| An unsigned zone | The IETF draft's advice (§1.3): several resolvers in different places, repeated over time. That is the majority of three and the lease |
| Caches | Google keeps an answer at most about six hours ([FAQ](https://developers.google.com/speed/public-dns/faq) [V]); Cloudflare three [S]; Quad9 twelve [S]. No resolver documents a cap for "no such name". Plain sets no rule on the TTL (§2.3); the lease and the re-checks at 1 and 13 hours bound a stale answer |
| Dangling and expired domains, delegated subdomains, shared hosts | Unchanged by any easy path (§2.1, §6): the proof is still the record at `_plain.<host>`, read by the server |
| A token reused | Never: one per account and host, dead when the claim ends (§2.3). A one-tap link carries a token the server made; the template cannot carry anything else |
| An integration used to claim without control | It cannot: an integration never tells the server "verified". Only a person signed in at the DNS provider, with the right to edit that zone, can approve the write; then the server reads DNS as always |
| **The one-tap phishing link** | The real new risk (§8.1): an attacker starts a claim for a victim's site, takes the signed link out of his own app and sends it to the site's admin. Manual DNS has the same attack (§6, row 2) with more friction. A signed Domain Connect link has no expiry of its own and the provider writes before it returns, so nothing on Plain's return page can stop a late tap (review round 2). Therefore **each one-tap link carries its own value** (`easy_value`, a fresh token), and the server accepts that value as proof only if two resolvers confirm it within **30 minutes** of the link being made (a provider's own write shows in seconds). After that the value matches nothing, for ever: a link tapped the next day adds a dead record. Also: 6 links a day per claim; the provider's page names Plain and shows the record; the template is signed, so nobody else makes links in Plain's name; Plain's owner gets the push for every new claim; everything a claim did is undone when it is revoked. Within the 30 minutes a link cannot be bound to the person who taps Connect: Domain Connect has no such thing. **Narrowed, not solved** |
| The signing key | One RSA key in the server's secrets; the public half in a TXT record under `plainbrowser.com`. A stolen key lets someone make consent links for `_plain` records, nothing else: no claim is won without the server's own token. Rotated by publishing a second key name |
| `_domainconnect` pointing somewhere bad | The server **never fetches a provider's settings** from a host that DNS names: that would be a request to an address a stranger chose (§2.5). It only reads the TXT through the resolvers and compares it with its own table; the flow's address always comes from the table |
| The web flow in the app | `ASWebAuthenticationSession`, never a web view of Plain's own (RFC 8252: an app "MUST NOT use embedded user-agents", [RFC](https://www.rfc-editor.org/rfc/rfc8252) [V]), so the provider's sign-in happens where Plain cannot read it. The return is an `https` callback on `plainbrowser.com` ([Apple](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/callback) [V]) with the `state`. The app treats the callback as untrusted: it carries no token, changes no state, and only makes the app ask the server to look. No OAuth code exists in this flow, so there is nothing for PKCE to protect |
| Who learns the owner | Nobody new (§3.5). The provider learns that its customer added a Plain record, which the zone shows anyway; the link names no account |
| Other TXT records at `_plain` | The template adds beside them (`txtConflictMatchingMode` `None` and `multiInstance` true, so a provider that tracks applied templates does not replace an earlier instance): a tap on Connect never deletes another account's record. A provider is turned on only after two accounts applied the template to one test zone in turn and both records stood. Removing a rival's record stays a deliberate act in the DNS panel (§2.6) |

### 8.6 The flow for Plain

The same screen as §4.2; one thing changes by what the server found.

```
Your Site
nytimes.com                                             Done

Add this record at Cloudflare.

  [ Add It at Cloudflare ]              (phase 2, where the template is in)

  Type      TXT                                   [copy]
  Name      _plain                                [copy]
  Value     plain-site=k7f3m2qx9d4hvw8z…          [copy]

  [ Open Cloudflare ]   [ Send to Someone ]

  ◌  Waiting for the record.
```

- **The provider is found, never asked**: from the zone's name servers and its `_domainconnect`
  record, through the same resolvers, by the job (§5.4). Until it is known, and when it is
  unknown, the sentence is "Add this record where nytimes.com's domain is managed."
- **Add It at Cloudflare** (only where one-tap exists for that zone; opening it starts the
  looking, as copying the Value does) opens the provider's own
  page in a system sign-in sheet. Connect there, the sheet closes, and the status line is
  already looking. Cancel there: the sheet closes, nothing else happens. No "Verify", no
  "Done" to press.
- **Open Cloudflare** (the manual door) opens the provider's DNS page in a new tab of Plain
  itself: Plain is a browser, the person is signed in there or signs in, pastes, and comes
  back by the tab switcher. Copying the Value first is what starts the looking (§2.5).
- The rows stay on every path: they are the truth of what gets added, and the way for anyone
  whose provider has no button.
- **State is motion**, as §4.3: the spinner, then the checkmark drawn. The status line's words
  are §4.4's. New ones: none: after a one-tap flow the line is "Waiting for the record." like any other, since a
  record that is late and a provider that refused look the same from outside; the rows are
  right there.
- Strings added: "Add It at Cloudflare" (the provider's name), "Open Cloudflare", "Add this
  record at Cloudflare.", and one path line per provider from the server's table, under the
  sentence, footnote, ink secondary ("Domains, nytimes.com, DNS, Add New Record"): the taps
  between the provider's front page and the field, since Open GoDaddy lands on a list of
  domains.

### 8.7 Phases and cost

No paid wrapper, at any phase (owner, 2026-12-09: no new cost). §8.3's verdicts stand as research.

| Phase | What | Cost | Tests |
|---|---|---|---|
| **1** (step 10) | Manual, made easy: the provider named from the name servers; its DNS page one tap away, in a tab; copy rows; looking with no button; each mistake named (§4.4) | **$0.** One more lookup per new claim | The table's vectors; every link in it is a fixed `https` address and nothing from DNS is ever opened or fetched; unknown falls back |
| **2** (step 11, its own design first; round 3) | One-tap. Open for that design: a link's value that is confirmed in time must become the claim's standing value, or the first daily check pauses a holder whose record stayed (round 3, abuse 2). Then: Plain's template merged; Cloudflare first, GoDaddy when it answers, others as they reply. Porkbun's own DNS Connect is **not** in this phase: it is a different mechanism (a signed request listing records, which can replace records and removes a conflicting CNAME), and needs its own short design first: one TXT only, no replace, a 30-minute value, its own secret, a fixed return address. Per provider, a row in the server's table turns it on; `claims easy <provider> on\|off` turns it off at once | **$0** in fees. An RSA key, a TXT record, a logo, some emails and waiting | The signature against the spec's vectors and Cloudflare's rule (`sig` last); a link only for the claimant's own live claim, 6 a day; **a link's value confirmed 31 minutes after it was made proves nothing**; `multiInstance`: two accounts apply the template to one test zone and both records stand; the callback changes no state whatever it carries; **a "success" callback with no record in DNS leaves the claim pending**; the template's data can only be `plain-site=` and 32 base32 characters; no route ever stores or returns a provider credential; one-tap off for a provider leaves the manual path whole |

Old builds see none of it: the claim screen is new with step 5, and each addition here is a
field in the claim's answer (`provider`, `open_url`, `easy_url`) that a build without it
ignores.

## 9. The builder's tables (round 3)

These three tables are the contract. Where prose elsewhere differs, they win. Every row of §9.3
is one test; its id is in the test's name or comment.

### 9.1 Limits

Every limit is enforced on the server, in the transaction of the request or the job that it
bounds; the app only words the refusal. "Day" and "hour" are UTC-aligned windows of moderation
§4.2's `rate_counters` (`account_id`, `kind`, `scope`, `window_start`); the server-wide ones use
the nil account id. A refused action counts nothing. Comparisons: a limit of n allows n.

| Id | Limit | Number | Scope, window, storage | Over it |
|---|---|---|---|---|
| L1 | Claims started | 3 a day; 1 under 7 days old | account; day; `claim_start` | `429`, `limit: daily` ("You can add another site tomorrow.") |
| L2 | Unfinished claims (pending or waiting) | 5; 1 under 7 days old | account; rows counted under its guard | `429`, `limit: open` ("Finish or remove a site first.") |
| L3 | Sites held (active or paused) | 20 | account; rows counted under its guard, at start and again at activation | Start: `429`, `limit: held`. Activation: the claim stays `waiting` |
| L4 | Hosts with a holder, whole server | 20,000 | count at start | `429`, `limit: server` ("Plain can't take new sites right now.") |
| L5 | A pending claim's life | 7 days from its start, or from its fall back from waiting | `expires_at` | Ends `expired` (at equality) |
| L6 | A waiting claim's life | 30 days from its start, never extended | `expires_at` | Ends `expired` |
| L7 | "Look now", per claim | 1 in 30 s | `looked_at` on the claim, a true cooldown | The claim as it stands, `200` |
| L8 | "Look now", per claim | 30 a day | account; day; `claim_look`, scope the claim id | Same |
| L9 | "Look now", per account and host | 20 an hour | account; hour; `claim_look_host`, scope the host | Same |
| L10 | Powers lease (`confirmed_until`) | 72 hours from the last confirmation | the claim | Powers and `claimed` stop, by the clock |
| L11 | Settings (`effects_until`) | 7 days from the last confirmation, never lowered | the claim | Ends `lapsed` before any proof is applied |
| L12 | Replacement notice (`replace_after`) | 24 hours, set once per pause | the claim | The first check after it that confirms a rival replaces the holder |
| L13 | First re-checks of a new holder | 1 hour and 13 hours after activation | the host's schedule | — |
| L14 | One resolver request | 3 s; 16 KB body; 16 records; 4 KB of TXT | per request | `broken` |
| L15 | One check | 4 s for the three, side by side | per check | the late ones `broken` |
| L16 | A resolver that answered `429` | not asked for 10 minutes | process memory | `broken` meanwhile |
| L17 | Unknown answers | a retry in 15 to 90 minutes, at most 4 a day | the host's row (`retry_day`, `retries`) | the normal schedule |
| L18 | A job run | 120 hosts, 16 checks at once, no new check after 20 s, leases of 2 minutes | per run | the rest next run |
| L19 | Checks a day, whole server | 250,000 for hosts with a holder; 100,000 for the rest and "look now" | nil account; day; `claim_checks`, scope `held` or `other` | That lane stops until the next day; the held lane is never lent |
| L20 | "New site claim" pushes to Plain's owner | 1 an hour | `settings.claims_push_at` | Not sent; the next claim's push says it |
| L21 | Log rows | 400 days | the daily sweep | Deleted |
| L22 | Ended claims | Never held: 30 days. Held: 400 days | the daily sweep | Deleted |
| L23 | Hide, unhide, pin, unpin (step 6 on) | 120 an hour together | account; hour; `claim_act`, scope the host | `429` |
| L24 | Owner mode changes (step 8) | 6 a day | nil account; day; `claim_mode`, scope the host, across claims; Stop Managing counts | `429` |

Capacity, at the worst: 20,000 held hosts, each looked at once a day and retried 4 times, is
100,000 checks; a run that meets only 4-second lookups still does 80 checks, 115,200 a day. The
held hosts whose lease ends soonest go first, so an outage spends the day on those at risk.
Requests are 3 a check: at most 1,050,000 a day, about $1.60 a month of egress (§5.6).

### 9.2 State machines

**A claim.** In one check, in this order: (1) clock events for every claim loaded; (2) the
holder's own answer; (3) the waiting and pending claims' answers; (4) replacement; (5) with no
holder, activation of the first ranked candidate that passes the guards (§2.6); (6) the
host's next look. "There", "Gone", "Unknown" are §2.5's verdicts for that claim's own value.

| State | Event | Result |
|---|---|---|
| pending, waiting | `now >= expires_at` | ended `expired` |
| active, paused | `now >= effects_until` | ended `lapsed`; settings undone; the host is looked at at once |
| active | There | active; `confirmed_until` = now + 72 h, `effects_until` = now + 7 d |
| active | Gone | paused; push "Plain can't find …" |
| active | Unknown | no change (powers end by the clock) |
| paused | There | active (resumed); both clocks renewed; `replace_after` cleared |
| paused | Gone, Unknown | no change |
| paused, `replace_after` null | a waiting claim There | `replace_after` = now + 24 h |
| paused, `now >= replace_after` | a waiting claim There | the holder ends `replaced`; the first ranked such claim activates (guards) |
| paused, `now >= replace_after` | no waiting claim There | no change |
| pending | There, no holder, ranked first, guards pass | active; both clocks set; `expires_at` cleared; pushes |
| pending | There, otherwise | waiting; `expires_at` = start + 30 d |
| pending | Gone, Unknown | no change |
| waiting | There, no holder, ranked first, guards pass | active |
| waiting | There, otherwise | no change |
| waiting | Gone | pending; `expires_at` = min(start + 30 d, now + 7 d) |
| waiting | Unknown | no change |
| any not ended | the guards fail at activation: cap | waiting (from pending: `expires_at` = start + 30 d) |
| any not ended | the guards fail at activation: denied, banned | ended `denied` or `banned` |
| active, paused | Stop Managing | ended `released`; the host is looked at at once |
| pending, waiting | Stop Managing | deleted |
| active, paused | `claims revoke <host>` | ended `revoked`; the account barred from the host |
| any not ended | `claims revoke --account` | ended `revoked`; the account barred from each host |
| any not ended, covered | `claims deny add` | ended `denied` |
| ended | `claims deny remove`, any command | no change |
| any not ended | ban | ended `banned` |
| any | Delete Account | not ended: ended `account_deleted`; every claim of the account: `account_id`, `record_value` cleared; its log rows' `actor` cleared |
| any | `claims_mode` = `off` | routes `404`; checks of hosts with a holder go on (renew, pause, clock ends); no activation (a pending claim found stays pending); no pushes |
| any | `claims_mode` from `off` to `staff` or `on` | nothing at once; the next check of each host applies as usual; no pushes for what happened while off |
| any | `claims_mode` from `on` to `staff` | existing claims go on; only staff may start new ones |

**A host's schedule** is §2.5's "When it looks". Its lease: taken in one statement with a new
`lease_seq`; an answer is applied only under the same `lease_seq`; a lease past `leased_until`
can be taken by the next run or a "look now".

### 9.3 Edge cases, one test each

| Id | Case | Expected |
|---|---|---|
| E1 | `co.uk` | Not claimable: public suffix |
| E2 | `github.io`, `blogspot.com` (PRIVATE suffixes) | Not claimable: public suffix |
| E3 | `alice.github.io`, `deep.alice.github.io`, `shop.myshopify.com` | Not claimable: under a private suffix |
| E4 | `www.nytimes.com` | Not a key (the key is `nytimes.com`) |
| E5 | `NYTimes.com` | Not a key |
| E6 | A 247-byte host | Not claimable: too long; 246 bytes is claimable |
| E7 | 1,000 new values | All distinct, 43 bytes, lowercase base32; malformed values refused |
| E8 | Short names | `_plain` for `nytimes.com`; `_plain.cooking` for `cooking.nytimes.com`; `_plain.a.b` for `a.b.example.co.uk` |
| E9 | Record name | `_plain.nytimes.com` |
| E10 | The exact value | found |
| E11 | The value split into two strings | found (joined) |
| E12 | The value in quotes, with spaces | found |
| E13 | Owner name in mixed case | found |
| E14 | Only other values, or a cut value | absent |
| E15 | A CNAME at the name, even with the value at its target | alias |
| E16 | A DNAME | alias |
| E17 | NXDOMAIN, or NOERROR with no records | absent |
| E18 | SERVFAIL, REFUSED | broken |
| E19 | Truncated | broken |
| E20 | 17 records | broken |
| E21 | Over 4 KB of TXT | broken |
| E22 | Garbage, a query instead of a response, the wrong question | broken; the value at another name or in another class: absent |
| E23 | found, found, broken / found, found, absent | There |
| E24 | found, broken, broken / found, absent, broken | Unknown: one resolver never renews |
| E25 | absent, alias, found / absent, absent, broken | Gone |
| E26 | absent, broken, broken | Unknown: one resolver never pauses |
| R1 | A check | Three POSTs of `application/dns-message`, the same question, side by side |
| R2 | One resolver hangs | It is `broken` after 3 s; the check ends by 4 s with the other two |
| R3 | One resolver answers `429` | `broken`, and it is not asked again for 10 minutes |
| R4 | A non-200 status or another content type | `broken` |
| R5 | A body over 16 KB | `broken` |
| R6 | One resolver lies (found), two say absent | Gone |
| R7 | The context is cancelled | Every answer `broken`, the check returns |
| S1 | Start a claim | `201`, pending, a valid value, `name` and `full_name`; first look 15 minutes later |
| S2 | Start again, same account and host | `200`, the same claim and value |
| S3 | Start: not a key / a public suffix / a denied host / a host under a denied one / a host the account was barred from | `400 bad_host` / `403 not_claimable` for the rest |
| S4 | `claims_mode` off: every route; staff: a non-moderator starts, a moderator starts | `404` everywhere; `404`; `201` |
| S5 | pending, There, no holder | active; both clocks; a push to the claimant and "New site claim" to the owner |
| S6 | Another account's claim There while a holder is active | waiting; 30 days; `other.value` is the holder's value |
| S7 | active, Gone | paused; push |
| S8 | paused, There | active; same value; clocks renewed |
| S9 | active, no confirmation for 72 hours, the job stopped | Powers false from the 72nd hour; settings true until day 7; stored state unchanged |
| S10 | `effects_until` passed with the job stopped, then a check finds the record (and at equality) | ended `lapsed`, not renewed |
| S11 | active, only Unknown for 7 days | ended `lapsed` by the sweep |
| S12 | Holder paused, a rival There; 24 hours later the rival There | `replace_after` set; then the holder `replaced`, the rival active |
| S13 | At `replace_after` the rival is Unknown | No change; the holder lapses at `effects_until` |
| S14 | Rivals come and go | `replace_after` never moves; cleared when the holder is There |
| S15 | Holder There and a rival There | Holder renewed; rival stays waiting; `replace_after` cleared |
| S16 | No holder; a waiting claim and two pending claims There | The waiting claim active; the others waiting |
| S17 | waiting, Gone at day 29 | pending, ends at day 30 |
| S18 | pending at 7 days, found in the same check (and at equality) | ended `expired` |
| S19 | One resolver finds the value, two are broken | Unknown: nothing renewed, nothing activated |
| S20 | A released claim's record still in DNS; the same account starts again | A new value; the old record proves nothing |
| S21 | Holder released with a waiting rival | Holder ended `released`; host looked at at once; rival active |
| S22 | Stop Managing a pending claim; a claim of another account | The row is gone; `404` |
| S23 | `claims revoke <host>` | Holder `revoked`, barred; its new start `403`; another account's waiting claim takes over at the next check |
| S24 | `claims revoke <host>` with no holder | An error; nothing written |
| S25 | `claims revoke --account` | All its claims `revoked`, each host barred |
| S26 | `claims deny example.com add`; `--exact`; `remove` | Claims on `example.com` and `blog.example.com` `denied`, activation refused; `--exact` spares `blog.example.com`; remove leaves ended claims ended |
| S27 | Ban; a candidate whose account is banned at activation | Claims `banned`; the candidate `banned`, the next one active |
| S28 | Delete Account | Claims `account_deleted`; `account_id`, `record_value` null; log `actor` null |
| S29 | 20 held, the 21st There | waiting; after one is released, the next check activates it |
| S30 | One account with 19 held; two hosts activate it at once | Exactly one active, the other waiting |
| S31 | Check A's lease is taken over by check B; A applies late | A's answer dropped |
| S32 | "Look now" in the cooldown; while the job holds the lease | The claim as it stands, no lookup |
| S33 | "Look now" problems | `wrong_value` (other TXT at the name), `alias`, `unreadable` (two broken), `none_yet` |
| S34 | "Look now" or GET of another account's claim | `404`; GET lists only one's own |
| S35 | GET | Open claims, and those ended in the last 30 days only |
| S36 | Privacy: the claim answers a rival gets; `read` with claims on and off | No holder account id or handle; `read` byte-identical |
| S37 | `claims_mode` off with a holder and a pending claim whose record appears | Holder renewed quietly; pending stays pending; no push. Back on: the next check activates |
| S38 | 600 pending claims of strangers on a held host | A check loads only the holder, the waiting and the found claims; none of the 600 changes |
| S39 | The daily sweep | Never-held ended claims gone after 30 days; log rows after 400; host rows without a live claim gone |
| S40 | Two activations within an hour | One "New site claim" push to the owner |
| L1 | A 4th start in a day; a new account's 2nd | `429 daily` |
| L2 | A 6th unfinished claim; a new account's 2nd | `429 open` |
| L3 | Start with 20 held | `429 held` |
| L4 | Start when the server holds its cap of hosts | `429 server` |
| L8 | The 31st "look now" of a claim in a day | The claim as it stands, no lookup |
| L9 | The 21st "look now" of an account on one host in an hour | Same |
| L17 | Unknown answers all day | At most 4 retries, then the normal schedule |
| L19 | The held lane's budget used up | No check of held hosts until the next day; the other lane goes on |

## Decided (owner, 2026-12-09)

All five as recommended, and a sixth of his own.

| # | Question | Decided |
|---|---|---|
| 1 | Can a site owner make a comment disappear, or only move it one tap away? | **One tap away** ("3 Hidden by nytimes.com"). Only Plain removes |
| 2 | DNS only, or also a file on the site? | **The DNS record only.** §2.4's file stays unbuilt |
| 3 | One claim per thread, or one per domain covering its subdomains? | **One per thread** |
| 4 | When the record disappears: how long before the claim is lost? | **Powers stop when Plain sees the record gone; the claim and its settings wait 7 days**, 1 day if someone else has proven the site. (Written down in §2.5 as two clocks: the 7 days run from the last time the record was confirmed) |
| 5 | Does Plain approve claims first? | **No.** A push per new claim, and `claims revoke` |
| 6 | Is the owner shown? (owner, 2026-12-09, unasked: "the site comments should show no indication of who the owner is, ever") | **Never.** No mark, no handle, no field. Acts are the site's. §3.5 |

Recorded in `docs/decisions.md`, "Site claims".

## Review history

2026-12-09, one round, two reviewers in parallel, same adversarial brief ("find how someone
claims a site they do not control, keeps a claim after losing the domain, uses a claim to harm
commenters or censor, or makes the server do work or requests it should not"). Codex read the
repo (18 blocking, 5 minor). Neon (Gemini 4) got the document inline and ran nothing (19
blocking, 6 minor). Full texts: `build/site-claim-design-proof/reviews/` (not in git). The
fixes below are in the text above and were **not re-reviewed**; the build's code reviews
should check them.

**Found by both, fixed:**

- A record with a long TTL stays in resolver caches after it is deleted, so "gone within a day"
  was false. Now: TTL over a day is refused, the first re-check waits for the TTL, and the
  promise is "about two days".
- One resolver could keep a claim alive (the single-resolver daily check; `unknown` for 14
  days). Now: every check asks three, a plain majority decides, and a claim is a 72-hour lease
  enforced by the clock on every use.
- The lock order deadlocked a hide against the end of a claim. Now: a hide never writes a
  comment row, so ending a claim takes no comment lock.
- Claiming an opted-out host deleted Plain's opt-out. Now: a claim never touches it;
  `claims adopt-optout` is Plain's explicit move.
- Delete Account left the account on the claim row. Now: cleared, and the schema allows it.
- Waiting claims had no way out and could be promoted on an old confirmation. Now: back to
  pending when their record goes, 30 days at most, promoted only by the deciding check.
- The record's short name was wrong for a subdomain with its own zone. Now: from the zone (an
  SOA lookup), not the suffix list.
- No rate limit on mode changes; the log grew without bound. Now: 6 a day, changes only, 400
  days for every log row.
- The reported-comments filter (a later power) let an owner find reporters with bait. Dropped.
- Hosts over 246 bytes; `claims grant` without expiry or schema support. Fixed.

**Codex only, fixed:**

- Two checks of one host could apply out of order. Now: an advisory lock per host.
- A late or overloaded job left powers alive. Now: the lease and `effects_until` are clock
  conditions in the queries; new claims are refused before held ones outgrow the budget.
- Old apps would have shown a thread with comments silently gone. Now: an old app gets the
  thread unhidden.
- "No replies under a hidden comment" let an owner run a thread into expiry, could not be
  enforced with today's reply payload, and left hidden sub-threads unreadable. Now: a hide
  changes only where a comment is listed; replies work; `replies` takes `hidden: true`.
- Stored `reply_count` and hides would have fought. Now: the stored count is never changed by a
  hide; the shown count subtracts.
- `claims revoke` left a second account of the same attacker waiting. Now: `deny` ends every
  claim on the host; revoke also ends the account's other claims there.
- The privacy sentence said resolvers never see an account while the record held the handle.
  Now true: the record names nobody.
- One message for all limits. Now: three.

**Neon only, fixed:**

- The handle in the record goes stale after a handle change, and a freed handle misleads anyone
  reading the zone. Now: `plain-site=<token>`, no handle.
- "No `absent`" gave one resolver a veto, and Quad9's main service refuses listed names. Now: a
  majority.
- Returning to Plain between copying Name and Value fired a look before the record existed and
  got "no such name" cached. Now: nothing is looked up until the Value was copied or sent; then
  on return and each minute for 5 minutes; 30 minutes without the app.
- A curious tap on This Is My Site made a claim kept for 400 days. Now: closing before copying
  deletes it outright.
- New-claim pushes shared the report pushes' cap and could crowd them out. Now: their own cap.
- A revoked account could claim the same host again in seconds. Now: refused.
- The 24-hour notice had no defined start. Now: `replace_after`, from the later of the pause
  and the rival's confirmation.
- One stranger could use up a host's "look now" allowance. Now: per account and host.
- Slow name servers could fill all 8 check places; pending claims could eat the day's budget.
  Now: separate places and budgets, one check per zone at a time, random retry times.
- The denied list matched exact hosts and lived in two places. Now: one table, a host and
  everything under it.
- An owner's Off outranked Plain's Off in the answer, and the hidden list ignored it. Now:
  Plain's switches rank first; every route applies the effective mode.
- DNS wire rules (truncation, codes, DNAME, name case). Written down.
- Hide told `deleted` from Plain-removed; a hide kept the pin; the pinned comment showed twice;
  an ended claim's reason could be overwritten. Fixed.
- Send to Someone lacked the full name and the date; no page for a reader without Plain. Added.
- The file fetch's address rules named too few ranges. Now: IANA's special-purpose registries.

**Round 1 fixes changed again in round 2** (below): the TTL rule is gone; the lease is now two
clocks; Quad9's unfiltered service replaced its filtered one; an unused claim is deleted after a
day, not when the screen closes.

**Rejected, and why:**

- *Accept only TTLs of an hour or less* (Neon). Some panels fix the TTL above an hour, and their
  owners could never claim. A day, with the first re-check after the TTL, bounds the same risk.
- (Withdrawn: Neon's "replace Quad9's filtered service" was first rejected on a wrong memory.
  Quad9's `dns10` has no threat list and does validate DNSSEC, read in its docs; §2.5 now uses
  it.)
- *An "I've Added It" button or a confirmation step before the record* (Neon). The owner asked
  for no Verify loop, and Plain adds no step where a rule can do it: looks start with the
  copy, and an unused claim deletes itself.
- *Pause the claim when the holder changes handle* (Neon). Moot once the record names nobody;
  a misleading handle is rule 8 and a revoke, as everywhere.
- *A notice to legacy apps telling them to update* (Codex's alternative). Old apps simply keep
  the unhidden thread; no new string in a shipped app.
- *An expiry grace for hidden threads* (Codex). Not needed once a hide no longer blocks
  replies: a hidden thread expires exactly as it would have.
- *Stopping temporary DNS access, a stolen DNS login, or a routing hijack that outlasts the
  TTL.* Out of scope (§6): whoever writes the zone runs the site. The design bounds the harm:
  every power is undoable, shown and logged.

### Round 2 (2026-12-09)

On the fixed design plus what was new: the owner's decisions (nobody learns the owner), §8
(the easy DNS step), the switch and the limits table. Same two reviewers, in parallel, with
the brief widened to "find any way a reader or another client learns which account owns a
site" and "find where an easy path weakens the proof, leaks a token, or lets someone claim a
site they do not control". Codex: 16 blocking, 4 minor. Neon: 19 findings. Fixed in the text
above; **these fixes were not reviewed again** (two rounds done; the build's code reviews hold
them).

**Found by both, fixed:**

- A signed one-tap link never expires and the provider writes before it returns, so "dead
  after 10 minutes" was false. Now each link has its own value that proves anything only for
  30 minutes.
- The version gate said "step 5" where the hidden view ships in step 7: a build in between
  would have lost comments. Now one version per capability, and one switch per power.
- A lease that ran out dropped the settings, and the pause then brought them back. Now two
  clocks, both set only by a confirmation; settings never return once theirs ran out.
  `replace_after` is set once and not moved by rivals coming and going.
- A granted claim could not be replaced or lapse. Now a rival's confirmation alone starts its
  24 hours.
- `off` did not cover the hide, pin and hidden routes, in-flight checks or an adopted opt-out,
  and would have let every lease die. Now it covers every new route, is read again when a
  check is applied, the opt-out row is kept, and the job keeps renewing quietly.
- "No lookup before the copy" clashed with showing the provider and the short name first. Now
  the zone and provider lookups run at once; only the look for the record waits.
- "Look now" answered `429` in one place and a stored answer in another, and its 6 an hour was
  used up by the screen's own looks. Now 20, and always the stored answer.
- Porkbun's DNS Connect was planned under Domain Connect's rules. Now out of phase 2 until it
  has its own design.
- Leftovers: "name the holder in public", the "later filter", 200 hosts a tick, "pass as a
  site". Removed.

**Codex only, fixed:**

- `txtConflictMatchingMode` alone does not stop a provider replacing an earlier instance of
  the template. Now `multiInstance` too, and a two-account test before a provider is on.
- The "3 days from deletion" promise ignored caches. Now stated from the last confirmation,
  and from the deletion with the cache added.
- Denying a parent did not end claims under it; the cap of 20 was not checked at activation;
  many claimants on one host meant one unbounded transaction. Fixed.
- The budget could not carry 200,000 hosts through a resolver outage. Now 150,000, 4 retries
  a day per host, 16 places.
- Send to Someone through any messenger tells the recipient who sent it. Now said plainly.

**Neon only, fixed:**

- An SOA lookup on a subdomain that is a CNAME returns the hosting company's zone. Now the
  zone is the longest parent with its own SOA, inside the host's registrable domain.
- A resolver reports the time left in its cache, not the zone's TTL, so the TTL rule could
  not be enforced. Dropped; the re-checks at 1 and 13 hours and the lease do its work.
- `alice.github.io` and `x.substack.com` were accepted and would wait a week. Now refused.
- A hidden comment then deleted took its replies out of both lists. Now it stays in the
  hidden list as "Deleted comment".
- Closing the screen deleted a claim whose value had been typed into a laptop. Now 24 hours.
- Slow name servers with an unknown zone could fill the pending lane; strangers' subdomains
  could use up the host count. Now grouped by registrable domain, with a pending cap.
- A database leak does expose who owns what; a ban or deletion can be timed against a thread;
  a co-moderator invitation tells the invited. Now stated in §3.5 and §6.
- `revoke --account` did not bar the account; one check must move the holder too; the schema
  lacked `problem` and the budget's table; `_plain.www`; a paused claim's screen did not look.
  Fixed.

**Rejected, and why:**

- *Keep a report path to comments while an owner has the thread off* (Codex). It is today's
  opt-out exactly: a closed thread shows nothing, so there is nothing to report, and comments
  expire in it as they do now. "Everything is undone" means the owner's settings, not time.
- *A cap on unfinished claims per host* (Codex's alternative). Strangers could fill it and
  lock the real owner out; batches bound the work instead.
- *A provider-enforced expiry before any one-tap provider is turned on* (Codex). Domain
  Connect has none to offer; the 30-minute value gives the same result from Plain's side.
- *A step-by-step walkthrough per provider* (Codex). One path line from the server's table,
  not a tutorial: Plain does not ship screens of instructions that go stale with every
  provider redesign.
- *Defer every unverified [M] provider pattern out of the design* (Neon). They are marked, and
  the table is server data checked when built.


### Round 3 (2026-12-09, site-claim lane): did not converge, so the design was simplified

Two Codex rounds in parallel on the design as it stood (Neon's quota was out that night, so the
second reviewer was Codex again with a different brief). **Abuse** (claiming others' domains,
suffixes, takeover and expiry, the grace clock, what a claimant can do to others' comments,
the claimant's privacy, limits): 8 blocking, 7 minor, 12 contradictions. **Builder** (can this be
built, tests first, against the server as it is): 18 blocking, 4 minor, 5 cuts proposed. Full
texts: `build/site-claim-proof/reviews/round3-codex-abuse.md`, `round3-codex-builder.md`.

The round-2 fixes did not hold: the two clocks let expired settings come back after a late job;
the 30-minute one-tap value would have paused a holder whose record stayed; a grant could escape
replacement. Rather than a fourth round of patches, the lane brief's rule applied: simplify.

**Cut, and why:**

- **One-tap add (Domain Connect, `easy_value`)**: out of the build plan until it has its own
  design. The 30-minute value contradicted the standing record; a fix needs a promotion rule and
  link bookkeeping. §8's research stays. The paid wrapper (old phase 3) is gone: the owner ruled
  out paid wrappers.
- **`claims grant`**: a second kind of claim with its own lease, replacement and cap. Hosts
  without DNS cannot claim until owners ask.
- **`claims adopt-optout`**: an opted-out host stays Plain's to reopen with `comments optout`.
- **The SOA zone lookup and provider detection at the start**: the short name comes from the
  registrable domain; Copy Full Name covers a subdomain with a zone of its own. Provider naming
  and the doubled-name and wrong-name hints move to step 10, where their lookups are budgeted.
- **"No look until the Value is copied", the 24-hour deletion of unused claims and its refund**:
  the first look is at 15 minutes; Stop Managing deletes a claim that never held the thread.
- **Lowering `effects_until` to `replace_after`**: replacement needs a rival confirmed after the
  24 hours; otherwise the holder lapses as always.
- **The per-domain cap on unfinished hosts and the 20,000 unfinished hosts**: strangers could
  have used them to lock the real owner out (abuse 5). Per-account limits and the budget remain.
- **Batches of 500 per host and per-zone lanes**: a check now loads only claims that can move
  (the holder, waiting claims, claims whose value was found), so strangers' pending claims cost
  nothing; leases with a sequence number replace the advisory lock held across lookups, which
  would have held database connections during network waits (builder 6, 7).
- **Staff use of powers before their switch**: anonymous reads cannot tell staff apart. Testing
  in production uses `claims_mode` `staff`.
- **The public `claimed` line in phase 1**: "nytimes.com can hide comments." waits for Hide.

**Fixed:**

- Clock events come before proof events, at equality too: expired settings never come back
  (both, blocking 1).
- `claimed` has one predicate (active inside the lease); settings have another (builder 4).
- Hidden entries, nested hides, unhide of a deleted root and unpin are exact (§5.2, §5.3).
- Lock order covers several accounts; the job takes at most one account's guard per check, and
  re-decides under the locks (builder 9).
- The schema has every field the rules read, and the `settings` changes are written out
  (builder 10, 11); every time is the injected clock (builder 17).
- Limits have ids, windows, storage and refusals (§9.1); the cooldown is a stored time
  (builder 12). The mode limit counts per host across claims (abuse minor 2).
- Capacity is derived: 20,000 held hosts fit the worst day (abuse 8).
- A rival sees the holder's whole value, not a prefix (abuse minor 5).
- The deletion-time promise is no longer a number (abuse minor 4); the TTL leftover in §8.5 is
  gone; the privacy text says what correlation can show (abuse minor 7).
- The privacy test checks ownership fields, not the holder's ordinary author fields (builder 16).
- Capability thresholds are per build and platform (builder 19).

**Not re-reviewed.** The simplified design is the input to the build's own adversarial review;
the code review of phase 1 checks it against §9.
