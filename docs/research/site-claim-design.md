# Site claims: a site's owner manages its comments

Status: **design only, for after 1.0** (branch `site-claim-design`, 2026-12-09). No app or server
code exists for it. The owner decided its five open questions on 2026-12-09 ("Decided", below). Owner's ask, 2026-12-09: "we should have a way for users to claim a page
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
7. A site owner can: **hide** a comment, pin one, slow the thread, turn it off. Nothing else.
   **Nobody ever learns which account that is** (owner, 2026-12-09): no mark, no name, no field
   in any answer. What an owner does is done by "nytimes.com".
8. **Hidden is not gone.** A hidden comment leaves the thread and sits one tap away under "3
   Hidden by nytimes.com". An owner can demote criticism, never erase it. Only Plain removes.
9. The owner learns nothing private: no identities, no reports, no reporters, no editing, no bans.
10. Everything an owner does is logged, shown, and undone when the claim ends.
11. Plain stays the moderator (App Review 1.2). Report and Block stay on every comment, the
    owner's too. Plain can revoke any claim.
12. Cost: three small HTTPS requests per claimed host per day. Under $1 a month at 100,000 hosts.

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
  DNS; those owners write to Plain (`claims grant`).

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

**One check** asks for `TXT _plain.<host>` and sorts each resolver's answer:

| Answer | Meaning |
|---|---|
| `found` | The value is there (§2.3 steps 1 to 4) |
| `absent` | The name does not exist, has no TXT, or has TXT without this claim's value |
| `alias` | A CNAME or DNAME is in the answer |
| `broken` | Anything else: SERVFAIL or any code but NOERROR and NXDOMAIN, a truncated answer, not a response, a timeout, an HTTP error, too large, unreadable |

The question is sent with checking enabled (`CD` clear) so the resolver validates. Owner names
are compared without regard to ASCII case (resolvers may send mixed case back).

- **Confirmed there:** at least two `found`.
- **Confirmed gone:** at least two `absent` or `alias`.
- Anything else is **unknown**: no state changes, and the next check comes sooner (in 15 to 90
  minutes, at random, so a resolver's bad hour does not make a wave).

A plain majority, so no single resolver can confirm, keep alive, or veto (review, 2026-12-09).

**Every check asks all three.** One resolver's word never confirms anything and never keeps a
claim alive (review, 2026-12-09: with a single resolver in turn, one resolver an attacker can
influence would have renewed a claim alone).

**Two clocks on the row, both set only by a confirmation, both read at the moment of use**,
whatever the job did or did not do:

| Clock | Set to | Governs |
|---|---|---|
| `confirmed_until` | the confirming check + 72 hours | **Powers**: every owner action needs state `active` and `now() < confirmed_until` |
| `effects_until` | the confirming check + 7 days. Only ever **lowered** in between, to `replace_after` when a rival is confirmed (§2.6). Never raised except by a new confirmation | **Settings** (hides, pin, mode, `claimed`): they apply while the claim is not ended and `now() < effects_until` |

So settings outlive powers by design and never come back once their clock has run out: there
is no moment where comments unhide and hide again (review round 2). A job that is late,
overloaded or down keeps nobody in power and keeps no thread closed. A new confirmation sets
both clocks afresh and clears `gone_since` and `replace_after`.

Limits of one check: the three requests run side by side; 3 s each, 4 s in all; no retry inside a
check; 16 KB read per answer. At most 20 checks run at once on the server: 16 places for hosts
with a held claim, 4 for pending ones and "look now", and never two at once for names under
one zone (or, while the zone is unknown, one registrable domain), so slow name servers (3 s each) can only ever fill their own lane. **Checks of one
host never overlap:** a check takes a Postgres advisory lock on the host's key for its 4 seconds
(the job and "look now" alike; a second one waits or uses the answer just stored), so an older
answer can never be applied after a newer one.

**One lookup per host, not per claim.** All claims on a host read the same name, so the job
fetches the name once and applies the answer to every claim on it. Twenty accounts starting a
claim on one site cost what one costs.

**When it looks.**

| Claim is | Looks |
|---|---|
| Just started | The zone and provider lookups at once (§4.2); they are not proof and do not touch `_plain`. No look for the record until the Value was copied or shared, or a one-tap flow was opened. Then when the person comes back to Plain, and every 60 s for 5 minutes while the screen stays open (they may be typing it into a laptop). Without the app: at 30 minutes. Why so late: a look before the record exists gets "no such name" cached for up to hours (§1.4), and someone copying Name, then Value, returns to Plain in between |
| Pending | Then at 15 min, 30 min, 1 h, every 2 h until 72 h, every 12 h until day 7. Each time the app's claim screen comes to the front, at most once in 30 s and 30 times a day |
| Pending for 7 days | Ends ("Plain stopped looking.") |
| Active | 1 hour and 13 hours after it became active (a claim won through a short hijack dies here, once the caches forget, §8.5), then every 24 h, give or take 2 h so the load is spread |
| Paused | Every 6 h, and on "look now" from the claim's screen, as a pending one |
| Waiting (§2.6) | Every 24 h |
| Unknown result | Again in 15 to 90 minutes, at most 4 times a day for one host. The lease is not renewed, so 72 hours without a confirmation end the powers and the claim is paused; its settings end with `effects_until`, as always |

**Limits.** Every one is enforced on the server, in the transaction of the request or the job
that it bounds; the app only words the refusal. Per-account and per-claim counts use moderation
§4.2's `rate_counters` (the claim's id or the host as `scope`); "at once" limits are counts of
rows under the account's guard; server-wide ones are one counter row per day and lane.

| Limit | Number | Why this number | Over it |
|---|---|---|---|
| Claims started, per account | 3 a day; 1 a day under 7 days old | A person has a handful of sites; a new account is the cheap way to make lookups | `429`, `limit: daily` |
| Unfinished claims (pending or waiting), per account | 5; 1 under 7 days old | Each one is polled for a week | `429`, `limit: open` |
| Sites held (active or paused), per account | 20 | Above any single owner; an agency writes to Plain (`claims grant` has no cap) | `429`, `limit: held` |
| A pending claim's life | 7 days | Google names "two or three days" for DNS to show (§1.4); a week covers a slow IT desk | Ends, `expired` |
| A waiting claim's life | 30 days | Long enough to get the other record deleted; not a standing reservation | Ends, `expired` |
| "Look now", per claim | 1 in 30 s, 30 a day | Faster than DNS changes is waste; 30 covers a long evening of trying | The last stored answer, no error |
| "Look now", per account and host | 20 an hour | The screen's own 5 looks after a copy, three times over; one account's looks never use up another's | Same |
| Checks of one host | One at a time; an answer under 60 s old is reused | Twenty claimants cost what one costs | The stored answer |
| The lease (`confirmed_until`) | 72 hours | Three daily checks may fail before an honest owner loses the thread; a lost domain cannot hold longer | Powers stop, by the clock |
| First re-checks of a new holder | 1 hour and 13 hours after it became active | Past the longest cache any of the three resolvers keeps (12 hours, §8.5): a claim won from a record that was there for a moment dies here | Paused |
| Settings after the last confirmation (`effects_until`) | 7 days; lowered to 24 hours after a rival is confirmed against a paused holder (`replace_after`, set once) | A DNS move gets a week to be repaired; a rival waits one day, the holder's notice | Settings stop by the clock; the job ends the claim |
| One resolver request | 3 s; 4 s for the three; 16 KB; 16 records | A healthy resolver answers in well under a second | `broken` |
| Checks running at once | 20: 16 for hosts with a held claim, 4 for pending and "look now"; 1 per zone or registrable domain | Slow name servers can only fill their own lane; 16 places do 345,000 checks a day even if every one took 4 s | They wait |
| Hosts taken per job tick | 400 | 576,000 checks a day of headroom, above the budget | Next tick |
| Requests to resolvers, whole server, a day | 1,000,000: 700,000 for held claims, 300,000 for pending, "look now" and the zone lookups | About $1.50 a month of egress at the very most (§5.6) | That lane stops until the next day; held claims' lane is never lent out |
| Hosts with a held claim, whole server | 150,000 | 3 requests a day each, plus 4 retries for one host in ten, must fit the held lane | New claims refused, `limit: server` |
| Hosts with only unfinished claims | 20,000 on the server; 10 under one registrable domain | A stranger's subdomains must not use up the pending lane | `429`, `limit: server` |
| Claims handled in one transaction | 500 | Many claimants on one host must not hold locks long | The rest in the next batch, same answer |
| One-tap links, per claim | 6 a day; each link's value counts for 30 minutes (§8.5) | A link is for now, not for later | `429`; a late record matches nothing |
| Hide, unhide, pin, unpin, per claim | 120 an hour together | Two a minute is a busy moderator; more is a script | `429` |
| Mode changes, per claim | 6 a day | A thread that flips open and shut is being used against its readers | `429` |
| Log rows | Changes only; every row 400 days | A year of history for a dispute, then gone | Deleted by the daily job |
| "New site claim" pushes to Plain's owner | 1 an hour, apart from report pushes | Claims must never crowd out a report | Counted into the next push |

### 2.6 How long it lasts, and who wins

| State | Means | Powers |
|---|---|---|
| `pending` | Started; the record has not been seen | None |
| `active` | The record was confirmed; this account holds the thread | All of §3 |
| `waiting` | This account's record is confirmed, but another account holds the thread | None |
| `paused` | Was active; the record is confirmed gone | **None.** What was set stays in force |
| `ended` | Over, for good. Reasons: `released`, `expired`, `lapsed`, `replaced`, `revoked`, `denied`, `account_deleted`, `banned` | None; what was set is undone |

- **Only one claim per host is `active` or `paused`.**
- **Gone means paused at once.** No grace period with powers. The holder gets one push ("Plain
  can't find nytimes.com's record.") and the claim's screen says the same.
- **How fast, honestly.** Counted from the last confirmation, by the clock: powers at most 72
  hours, settings at most 7 days. Counted from the deletion of the record: a resolver may
  answer from its cache for some hours more (12 at the longest of the three, §8.5), and the
  next check is at most a day away, so the claim is usually paused within a day and a half; if
  checks then fail instead of answering, powers stop at most about 3.5 days after the
  deletion, and settings about 7.5. The design promises no more than that.
- **Paused until `effects_until`, then ended (`lapsed`)**: 7 days after the last confirmation.
  If the record comes back before (a DNS move that dropped it), the claim is active again by
  itself, same token, nothing to redo.
- **While paused, what the owner set stays**: hidden comments stay hidden, the pin stays, slow
  and off stay. Why: a DNS accident must not unhide 200 comments and reopen a thread for a week
  and then hide them again. The cost: a domain's former owner keeps a thread off for at most 7
  days after the pause, or 1 day if the new owner claims it (next point).
- **When a claim ends, everything it set is undone** in the same transaction: hidden comments
  return, the pin goes, the mode is open again, co-moderators are dropped. The log stays. The
  next holder starts clean. Why: the settings belonged to someone who no longer speaks for the
  site, and a hide is a site owner's taste, not Plain's judgement. Comments that broke Plain's
  rules were removed by Plain and stay removed.
- **Two claimants: the zone decides.** A second account can always start a claim on a claimed
  host. When its record is confirmed it is `waiting`, and its screen says that someone else manages
  the site, never who, and which record to delete (§4.4). Both records sit at the same name; whoever can delete the
  other's is the one who controls the zone. When one check confirms the holder's record gone,
  the holder is paused. **`replace_after`** is set once per pause, at the first moment when
  both are true (the holder is paused, a rival's record is confirmed): 24 hours from then. It
  is not moved when that rival leaves or another arrives, it is cleared only by the holder's
  own new confirmation, and `effects_until` is lowered to it if it is earlier (never raised).
  The first check at or after `replace_after` decides: if the holder's record is not confirmed
  there, the holder is `replaced` and the thread goes to **the oldest waiting claim whose own
  record that same check confirmed**; if no rival is confirmed in that check, the holder stays
  paused until `effects_until`. A waiting claim never becomes active on an earlier
  confirmation. The 24 hours are the holder's notice. With no holder, the first confirmed claim
  is active; of two confirmed in the same check, the one started first.
- **A granted holder** (§2.7) has no record to lose: a rival's confirmation alone sets
  `replace_after`, and the first check after it that confirms a rival replaces the grant. Its
  lease is the date Plain gave it; past it, it is paused and ends like any claim.
- **One check moves every claim on the host**, the holder's too, whoever asked for it. So a
  site's real owner who deletes a stranger's record and taps into their own claim screen
  starts the stranger's pause then, not a day later.
- **The cap of 20 held sites is checked at the move into `active`**, under the account's guard.
  A confirmed claim over the cap stays `waiting` ("Finish or remove a site first.").
- **A waiting claim whose record is confirmed gone** goes back to `pending` (it keeps its token
  and its 7 days from that moment, then `expired`). A waiting claim ends after 30 days in any
  case.
- **When a holder ends any other way** (released, revoked, banned, deleted), nobody is promoted
  on the spot: the host is checked at once, and the thread goes to the oldest waiting claim
  that this check confirms. A claim started later never jumps ahead of a waiting one it is
  checked with.
- **Every way into `active` checks the denied list and the account** (not banned, not deleted,
  not revoked from this host) in the same transaction.
- **Ended is final.** No route or command changes an ended claim or its reason.
- **A domain that changed hands** is the same case: the new owner's zone does not hold the old
  record, the old claim pauses at its next check, the new owner claims.
- **Giving it up:** Stop Managing in the app (`released`), or deleting the record.
- **Handing it to a colleague** is step 11: without it, the colleague claims with their own record
  and the old one is deleted, and the thread starts clean.

### 2.7 Disputes and Plain's override

| Case | Answer |
|---|---|
| Two people both say it is theirs | The zone decides (§2.6). Plain does not judge papers |
| A big site's staff says "we never asked for this" | Someone who can write their DNS did. They delete the record (the claim pauses at the next check) or write to Plain, which revokes and can deny the host |
| A trademark holder objects to a claim on someone else's domain | A claim says only "someone who controls this domain's DNS manages its thread", and names nobody. A complaint about the domain is a domain dispute (UDRP, a court); its result changes the DNS, and the claim follows. Plain revokes on a court order |
| An owner hides every critic | Allowed, and shown (§3.2). Plain steps in when hiding is used to harass a person, or on its own judgement |
| A claim made with a stolen DNS login | The real owner deletes the record; Plain revokes on request. All it did is undone when it ends |

Plain's commands (`plain-server`, each writes `ops_log`):

| Command | Does |
|---|---|
| `claims list [--host <host>] [--account <@handle>]` | Claims and their state |
| `claims show <host>` | The claim, its checks and its log (§5.4) |
| `claims revoke <host> --note <text>` | Ends the active or paused claim (`revoked`). Waiting and pending claims of **the same account** end too, and **that account can no longer claim that host** (a row in `site_claim_denied` with the account). Others' waiting claims stay: they hold their own proof |
| `claims revoke --account <@handle> --note <text>` | Ends every claim of the account, on every host, and bars the account from each of those hosts, as above |
| `claims deny <host> add\|remove [--exact] --note <text>` | The denied list: the host and every host under it, or with `--exact` that host alone. `add` ends **every** live claim the entry covers (the host's, and without `--exact` those of every host under it; `denied`), in one transaction; the same test guards every renewal and owner action, and no check can activate one afterwards |
| `claims grant <host> <@handle> --days <n> --note <text>` | Makes an active claim without a record, for a site Plain verified another way (a public-suffix operator, a host without DNS). Its lease is set by hand: at most 365 days, then it pauses and ends like any claim unless Plain grants it again. It has no record: the job's DNS answers never pause it, and its screen shows no record rows. A confirmed DNS claim by another account replaces it after the usual 24 hours. Listed by `claims list --granted` |
| `claims adopt-optout <host>` | For a host on the opt-out list whose holder asks: marks the list's row as adopted by that claim and sets the holder's mode to Off, so the holder can turn comments on. The row is kept: it counts again the moment the claim ends or `claims_mode` is `off`. Never automatic (§5.2) |
| `comments host`, `comments optout`, `comments mode` | Unchanged, and **always stronger** than a site owner's setting (§3.1) |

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

Add this record at GoDaddy, where nytimes.com's
domain is managed. Plain will find it.

  Type      TXT                                   [copy]
  Name      _plain                                [copy]
  Value     plain-site=k7f3m2qx9d4hvw8z…          [copy]

  [ Send to Someone ]

  ◌  Waiting for the record.
```

- **The sentence names the provider** when Plain knows it: the server reads the domain's name
  servers once and matches a short table (GoDaddy, Namecheap, Cloudflare, Squarespace, Wix,
  Google, Route 53, IONOS, OVH, Gandi, Hover, Porkbun). Unknown: "Add this record where
  nytimes.com's domain is managed. Plain will find it."
- **Three rows, each copies on a tap** (`doc.on.doc`; the toast "Copied"). Name shows the short
  form the panel wants. The server finds the host's zone when the claim starts: it asks for the SOA of the
  host and of each parent up to the registrable domain (4 names at most) and takes the longest
  one that itself has an SOA record and no CNAME. Never a name outside the host's own
  registrable domain: a host that is a CNAME to a hosting company must not be read as that
  company's zone. It gives the name relative to the zone: `_plain` for
  `nytimes.com`; `_plain.blog` for `blog.example.com` kept in `example.com`'s zone; `_plain`
  again when `blog.example.com` is a zone of its own. If the lookup fails, the full name is
  shown instead. The row's menu always offers Copy Full Name (`_plain.blog.example.com`). The
  value is shown whole, on two lines if it must, so it can be typed into a laptop.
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
- No Verify button. Once the Value was copied or sent, the app asks the server to look when the
  screen comes back to the front, and each minute for 5 minutes while it stays open; the server
  keeps looking for 7 days (§2.5). Done closes the sheet; the claim goes on.
- **A look costs little.** Opening the screen makes the claim (the record needs its token) and
  asks the resolvers which zone and provider the site has. The record itself is not looked for
  until the Value was copied or sent or a one-tap flow opened. A claim whose Value was never
  copied or sent is deleted outright after 24 hours (no row kept, its place in the daily limit
  given back), unless the record turned up meanwhile (someone typed it by hand; the 30-minute
  and later looks still run). So a curious tap on This Is My Site leaves nothing behind after a
  day.

### 4.3 How they know it worked

- On the screen: the spinner draws into `checkmark.circle.fill` (accent, `Motion.quick`), the
  line reads "nytimes.com is yours to manage.", haptic `success`. The record rows stay (it must
  stay in place), under one footer: "Keep the record. Plain checks it every day."
- Away from the app: one push, "nytimes.com is yours to manage." A tap opens the site's thread.
  Without notification permission, the Passport's Sites row shows it.
- Then Done, and the thread is where everything is.

### 4.4 When it does not work

The status line says what is wrong, in one sentence, from what the server saw. The server only
looks for a cause when the app asked for a look (two more lookups, at one resolver).

| The server saw | The line |
|---|---|
| Nothing yet | "Waiting for the record." (after an hour: "Still waiting. New records can take a day.") |
| The value at `<host>` itself, or at `_plain.www.<host>` | "The record is at the wrong name. Its name is _plain." (always the short name the screen shows, `_plain.blog` where that is it) |
| The value at `<short name>.<host>` or `_plain.<host>.<zone>` (the panel added the domain again) | "The record's name is doubled. Enter only _plain." (the short name shown on the screen) |
| TXT at `_plain` with another value from this account's older claim, or a cut or changed value | "The record's value doesn't match. Copy it again." |
| A CNAME | "_plain points somewhere else. Remove that, then add the TXT record." |
| Resolvers fail | "Plain can't read nytimes.com's records right now." |
| 7 days passed | "Plain stopped looking." with **Start Again** (a new claim, a new value) |
| Another account holds it, this record confirmed | "Someone else manages this site. Delete the record that starts plain-site=k7f3 and keep yours. nytimes.com is yours a day later." The start shown is the holder's value, long enough to tell it from the claimant's own. Never who |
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

### 5.1 Tables (one additive migration; nothing existing changes shape)

```sql
CREATE TABLE site_claims (
  id            uuid PRIMARY KEY,
  host          text NOT NULL,              -- the thread key (comments §4)
  account_id    uuid,                       -- no foreign key, as the comment tables; null once the
                                            -- account is deleted (ended claims only)
  record_value  text,                       -- 'plain-site=<token>', compared whole; null
                                            -- with the account
  method        text NOT NULL DEFAULT 'dns',  -- dns | granted
  state         text NOT NULL,              -- pending | active | waiting | paused | ended
  end_reason    text,
  owner_mode    text NOT NULL DEFAULT 'open',  -- open | slow | off, the holder's setting
  pinned        uuid,                       -- a comment id, or null
  created_at    timestamptz NOT NULL,
  confirmed_at  timestamptz,                -- the record was first confirmed
  active_at     timestamptz,
  confirmed_until timestamptz,              -- the lease: last quorum "there" + 72 h (a grant: set
                                            -- by hand). Powers need now() < this
  gone_since    timestamptz,                -- first confirmed gone, cleared when confirmed there
  replace_after timestamptz,                -- paused with a confirmed rival: set once (§2.6)
  effects_until timestamptz,                -- last confirmation + 7 days, lowered to replace_after;
                                            -- settings apply until then
  problem       text,                       -- the last look's diagnosis (§4.4)
  easy_value    text,                       -- a one-tap link's own value (§8.5) and the time
  easy_until    timestamptz,                -- until which it counts
  ended_at      timestamptz
);
CREATE UNIQUE INDEX site_claims_holder ON site_claims (host) WHERE state IN ('active','paused');
CREATE UNIQUE INDEX site_claims_open   ON site_claims (host, account_id) WHERE state <> 'ended';
CREATE INDEX site_claims_account ON site_claims (account_id) WHERE state <> 'ended';

-- One row per host with a live claim: the schedule and the last answer, shared by its claims.
CREATE TABLE site_claim_hosts (
  host        text PRIMARY KEY,
  next_check  timestamptz NOT NULL,
  zone        text,                         -- from the SOA lookup at the first claim (§4.2)
  provider    text,                         -- from the NS lookup (§4.2), filled by the job
  leased_until timestamptz,                 -- a check of this host is running until then
  checked_at  timestamptz,
  dnssec      boolean                       -- the last confirmed answer was validated
);
CREATE INDEX site_claim_hosts_due ON site_claim_hosts (next_check);

-- The holder's hides. The comment's own state (visible, held, removed, deleted) is untouched.
CREATE TABLE site_claim_hides (
  comment_id  uuid PRIMARY KEY REFERENCES comments(id) ON DELETE CASCADE,
  claim_id    uuid NOT NULL,
  by          uuid,                         -- the holder, or later a co-moderator
  at          timestamptz NOT NULL
);
CREATE INDEX site_claim_hides_claim ON site_claim_hides (claim_id);

-- The day's resolver requests, one row per day and lane (held, pending).
CREATE TABLE site_claim_budget (day date NOT NULL, lane text NOT NULL, used integer NOT NULL,
                                PRIMARY KEY (day, lane));

CREATE TABLE site_claim_log (
  id          bigserial PRIMARY KEY,
  at          timestamptz NOT NULL,
  claim_id    uuid NOT NULL,
  host        text NOT NULL,
  actor       uuid,                         -- null: the job or plain-server
  action      text NOT NULL,                -- started | confirmed | active | waiting | paused |
                                            -- resumed | ended | hide | unhide | pin | unpin | mode
  comment_id  uuid,
  detail      text                          -- end reason, mode, each resolver's answer as one word
                                            -- (found, absent, alias, broken); never a record's value
);
CREATE INDEX site_claim_log_host ON site_claim_log (host, id);

-- Plain's denied list. account_id null: nobody may claim the host (and, unless exact, any host
-- under it). account_id set: that account may not claim that host (after a revoke).
CREATE TABLE site_claim_denied (
  host        text NOT NULL,
  account_id  uuid,
  exact       boolean NOT NULL DEFAULT false,
  note        text,
  at          timestamptz NOT NULL
);
CREATE UNIQUE INDEX site_claim_denied_key ON site_claim_denied (host, coalesce(account_id, '00000000-0000-0000-0000-000000000000'));
```

`comment_hosts`, `comment_optouts` and `settings.comments_mode` stay Plain's own and are not
written by any claim route.

### 5.2 The visibility rule, extended

Comments §11's one rule gains one clause and one mode source:

- A comment is **hidden by the site** when it, or its root, has a row in `site_claim_hides`
  whose claim's settings apply.
- **A claim's settings apply** (hides, pin, mode, `claimed`) while the claim is not ended,
  `now() < effects_until`, and `claims_mode` is not `off`. **Its powers** need `active` and
  `now() < confirmed_until`. These are conditions in every query that uses them (the hide join
  goes through the claim's row), so a late job changes nothing (§2.5).
- **A hidden top-level comment its author then deletes** stays in the hidden list as "Deleted
  comment" with its replies, exactly as it would in the thread. One that Plain removes, or
  whose author is banned, takes its sub-thread out everywhere, as today. So hiding first and
  deleting after never makes replies vanish without a trace.
- `read`, `replies`, `get` and the index leave hidden comments out. `read` adds `hidden_count`:
  the entries the hidden list would return, counted by the same visibility rule (a hidden comment
  that Plain removed, that expired or whose author is banned is not counted and not listed).
  `one` returns a hidden comment with `hidden: true`, so a card sent in Messages still opens it,
  in the hidden view.
- **The hidden list** (`POST /v1/comments/hidden`) is flat: one entry per hide, newest hide
  first, 30 a page with a cursor. An entry is a hidden top-level comment, or a hidden reply with
  its (visible) parent. The replies of a hidden top-level comment are read through `replies`
  with `hidden: true`, 20 a page as always. Nothing returns a whole sub-thread at once.
- **Replies, likes and reports work on hidden comments as on any other.** A hide never touches
  the comment's row: not its state, `expires_at`, `last_reply_at`, `like_count` or
  `reply_count`. So a hidden thread lives and expires exactly as it would have, and nothing is
  lost that would not have been (review, 2026-12-09: a first draft refused replies under hidden
  comments, which let an owner run a thread into expiry, and could not be enforced, since a
  reply names an account, not a reply).
- **Counts.** `comments.reply_count` keeps its one meaning (replies that are visible, by an
  author who is not banned) and is never changed by a hide. The count a reader is shown in the
  thread is that number minus the root's hidden replies that are visible by the same rule, one
  indexed subquery on `site_claim_hides`. Ban, unban, delete and Plain's moves keep their
  existing arithmetic.
- **Mode.** Today's precedence is `global_off`, `opted_out`, `off`, `read_only`, `slow`, `open`.
  The holder's `owner_mode` joins it while the claim's settings apply, **below every switch of
  Plain's**: `global_off`, `opted_out` (Plain's list), `off` (Plain's), `read_only`, then the
  holder's `off`, answered as `opted_out` with `by_owner: true`, then `slow` (either's), `open`.
  So when both closed a thread, the answer is Plain's, and the holder gets no Turn On button
  (`can_turn_on` is false). Every route applies the effective mode, the hidden list and `one`
  too: an owner's Off closes the hidden view with the thread.
- **An opted-out host that gets claimed stays opted out.** The row in `comment_optouts` is
  Plain's and no claim touches it: the table does not say who asked, and the claimant may be
  someone else. The holder sees the off state without a button. If they want comments on, they
  write to Plain, which runs `claims adopt-optout` (§2.7) after a look.

**Old apps** (before this feature; told apart by the `Plain-Client` version every request
carries) get the thread as if nothing were hidden: hidden comments stay in `read`, `replies`,
`get` and the index, in their places. They get no `claimed`, `hidden_count` or `pinned`, and the
owner's Off and Slow as `opted_out` and `slow`, which they already know. Why: an app that
cannot show "3 Hidden by nytimes.com" must not be given a thread with the comments silently
gone (review, 2026-12-09). The cost: a hide does nothing for readers on an old app, until they
update. The app version that knows hides is the one that ships step 7.

### 5.3 Routes

All new routes need a bound session except the one read. Hosts go in bodies, never in paths, as
comments §5 requires.

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `POST /v1/sites/claims` | bound | `host` (a thread key; anything else `400 bad_host`) | `201` or `200` the claim: `{id, host, state, record: {type, name, full_name, value}?, provider?, problem?, expires_at?, paused_until?, other?: {value_start}, can_turn_on?}` (`record` absent for a granted claim; `name` and `provider` are filled in when the zone lookups return, the app shows the full name until then, so this route never waits on DNS). The account's open claim for the host is returned if there is one. `403 not_claimable` (public suffix, denied, name too long); `429 rate_limited` with `limit`: `daily`, `open`, `held` or `server` |
| `GET /v1/sites/claims` | bound | | `200` `{claims}`: every claim of the account that is not ended, and those ended in the last 30 days. It names no host the account is reading |
| `POST /v1/sites/claims/{id}/check` | bound, the claimant | | `200` the claim after one look now (or the shared answer under 60 s old). Sets `problem`: `none_yet`, `wrong_name`, `doubled_name`, `wrong_value`, `alias`, `unreadable`. Over a limit: `200` with the stored answer, never an error |
| `DELETE /v1/sites/claims/{id}` | bound, the claimant | | `204`; ends a claim that is not ended (`released`); an ended one is left as it is. A pending claim that was never looked up is deleted outright |
| `PUT /v1/sites/claims/{id}/mode` | bound, the holder, claim active | `mode`: `open`, `slow`, `off` | `200` the claim, with `can_turn_on` (false while Plain's own switch or opt-out keeps the thread off). The same mode again changes and logs nothing. `429` over 6 changes a day |
| `PUT` / `DELETE /v1/comments/{id}/hide` | bound, the holder of the comment's host, claim active | | `200` `{hidden, hidden_count}`; repeats change nothing. The holder check comes first: `403 forbidden` for anyone else, whatever the comment's state. Then only a `visible` comment can be hidden (`404` otherwise: a holder learns no more about a missing comment than a reader does). Hiding the pinned comment unpins it |
| `PUT` / `DELETE /v1/comments/{id}/pin` | same | | `200`; the comment must be top-level, visible and not hidden. Counts toward the 120 an hour, unpin too |
| `POST /v1/comments/hidden` | none | `host`, optional `cursor` | `200` `{entries, next?}`: 30 a page, newest hide first; each a hidden comment, with its parent for a reply (§5.2). Same visibility rule otherwise (state, expiry, bans, Plain's modes) |
| `POST /v1/comments/replies` | none | gains optional `hidden: true` | The replies of a hidden top-level comment |

`POST /v1/comments/read` gains, on the first page: `claimed: true` (an active claim inside its
lease; nothing about whose, §3.5), `hidden_count`, `pinned` (the comment, when it is readable; it is then left out of
`comments`, on every page).

The holder's own powers show in the app from `GET /v1/sites/claims` (fetched where the liked list
is fetched: when the sheet first opens in a run, signed in), not from the read, which stays
without an account. The server checks every action whatever the app shows.

**Locks, one order for everything:** the actor's `account_guard`, `rate_counters`, `comments`
rows (roots before replies, ascending id), then the `site_claims` row, then `site_claim_hides`.

- A hide or unhide takes the guard, the comment (its root first), then the claim `FOR UPDATE`,
  checks there that the claim is active, unexpired and the caller's, then writes the hide row.
  It writes no comment row.
- **Ending a claim takes no comment lock at all**: it locks the claim, deletes its hide rows,
  clears its pin and mode. That is possible because a hide never changed a comment's row
  (§5.2). So the job, a ban, Delete Account and `plain-server` can end a claim while a hide is
  in flight: the hide either committed before (its row is deleted) or waits for the claim lock
  and is then refused. No cycle exists.
- The job never holds a row lock while it waits on the network: the advisory lock on the host
  (§2.5) covers the lookups, and the claims are locked only to apply the answer.

### 5.4 The job

`check_site_claims`, on the runner's 60-second tick:

1. In one short transaction, take up to 400 hosts with `next_check <= now()` and no running
   check (`leased_until` past), hosts with a held claim first, oldest first, and set their
   `leased_until` to 2 minutes from now. No transaction is open during the lookups.
2. For each, at most 8 at a time: one check (§2.5), then in one transaction apply the answer to
   every claim on the host: pending to active or waiting, active to paused, paused to active or
   ended, waiting to active or back to pending, the 24-hour replacement, the 7-day and 30-day
   ends; renew `confirmed_until` on a quorum "there" and on nothing else. Write the log
   rows. Set `next_check` from §2.5's table, with the jitter.
3. Queue the pushes (to the claimant; "New site claim" to Plain's owner).
4. Each lane stops when its share of the day's budget is used (§2.5). The zone and provider
   lookups of §4.2 run here too, in the pending lane, never in a request.

Also: `expire_site_claims`, daily: deletes **every log row older than 400 days**, of live claims
too; deletes ended claims 400 days after they ended; drops `site_claim_hosts` rows without a
live claim. The log holds only real changes (a repeat writes nothing), and the limits of §2.5
cap it at 126 rows an hour per claim.

Delete Account ends the account's claims (`account_deleted`) and, in the same transaction,
clears what names the account: `account_id` and `record_value` on its claim rows, `actor` in
its log rows, `by` in hides it made as a co-moderator. What stays is "a claim on this host did
these things", with no account. A ban ends the claims (`banned`) and keeps the account id, as
the ban's own record does.

Health: the job joins the runner's health check; a count of hosts overdue by more than a day is
a line in `plain-server status`.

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

These are estimates, to be measured in step 2. The hard ceiling of 1,000,000 requests a day
bounds egress at about $1.50 a month whatever anyone does, and new claims are refused before
the claimed hosts outgrow it (§2.5). Nothing else is bought: no resolver service, no second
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
> comments, not to other people who claim it, and the record itself names nobody. The claim and its settings go when
> you stop managing the site or delete your account; the list of what was done is kept for up to 400
> days without your account.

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
| 15 | Keep a thread off or comments hidden after losing the domain | At most 7 days after the last confirmation (about 7.5 after the deletion), 1 day once the new owner's record is confirmed. Then undone, and never applied again |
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

- **Each power has its own switch too**: `settings.claims_powers`, a set of `hide`, `mode`,
  `pin`, empty at first. A power's routes answer `404` and its effect is not applied until it
  is in the set; accounts in `moderators` can use it before, to test in production. So a
  server step never needs `claims_mode` turned back from `on`.
- **The switch** is `settings.claims_mode`, next to `comments_mode`: `off` (the default the
  migration sets), `staff`, `on`. `plain-server claims mode off|staff|on` changes it.
  - `off`: every route this design adds answers `404 not_found` (claims, hide, pin, the hidden
    list, `replies` with `hidden`, one-tap links and their return page), `read` and the other
    comment routes answer byte for byte as today, and stored claims apply nothing (no hide, no
    pin, no mode, no `claimed`). The job keeps checking held claims quietly (no pushes, nobody
    new becomes active) so that leases are not all dead when the switch goes back on. The mode
    is read again in the transaction that applies a check and before a push is sent. An opt-out
    that a claim adopted (§2.7) counts again. A shipped app shows the claim screen's "Plain
    can't take new sites right now." A one-tap link already handed out cannot be called back;
    its value dies in 30 minutes (§8.5). Turning the switch off is the kill switch.
  - `staff`: only accounts in `moderators` may start a claim. Everything else as `on`.
  - `on`: for everyone.
- **Old builds keep working at every step**, by three rules the tests hold:
  1. Nothing is ever removed from or renamed in an answer an old build reads. New fields are
     additions; a 1.0 build's decoder is run against every new answer in the server's tests
     (the existing fixtures `comment-read-response.json` and `comment-one-response.json` must
     still decode, and a recorded 1.0 request must get today's answer with the switch `off`).
  2. New behaviour is given only to a build that says it understands it. The `Plain-Client`
     version a build sends decides, **one version per capability** (hidden view: the build of
     step 7; pin: the build of step 9; never "the build of step 5 and later"): a build without
     the hidden view keeps hidden comments in the thread; no build ever gets a mode or an error code it does not already know (an owner's
     Off is `opted_out`, Slow is `slow`).
  3. The server step lands, runs in production with the switch at `off`, then at `staff`, before
     the app step that uses it ships.

| # | Step | Where | Switch when it lands | An old build sees | Tests (failing first where practical) |
|---|---|---|---|---|---|
| 1 | **Rules, pure.** Claimable hosts (public suffix, denied list, length), the record's name, the value's format, the answer classifier (§2.3, §2.5) | Server | none needed: no route | Nothing | Vectors: every "none" host of comments §4, `co.uk`, `github.io`, `alice.github.io`, a denied host and one under it, 247 bytes; joined and quoted TXT; CNAME and DNAME; mixed-case owner names; truncation; 17 records; 5 KB; `alice.github.io` and `x.substack.com` refused |
| 2 | **The resolver client and the check.** DoH wire format to three resolvers behind an interface; majority; lanes and budgets | Server | none needed. `plain-server claims probe <host>` prints the three answers | Nothing | A fake resolver: every row of §2.5's tables, timeouts, `429` back-off, one liar among three, one refusing among three, each budget and lane full. One live test against `plainbrowser.com`, run by hand, never in CI |
| 3 | **Claims on the server.** The migration (additive; `claims_mode` = `off`), the claim routes, the job, the state machine, the lease, the log, pushes, `plain-server claims …`, Delete Account and ban | Server | `off`, then `staff`: Plain claims `plainbrowser.com` with `curl` | Nothing: no field is added to any comment answer yet | Each state move and each refused one; two claimants in every order; `replace_after`; pause and resume with the same token; a dead token never works again; the lease by the clock with the job stopped; one `found` among three renews nothing; a waiting claim that lost its record is never promoted; `deny` ends every claim and blocks activation; a revoked account is refused; two checks of one host never interleave; every limit of §2.5 at and over; Delete Account clears the account from claim, log and hides; **with the switch `off`, every route is `404` and `read` is byte-identical** |
| 4 | **`read` says a thread is claimed.** `claimed` on the first page, for builds that know it | Server | `staff` | Nothing (the field is not sent to it) | Old-build decoder fixtures; `claimed` only for an active claim inside its lease; **no answer of any comment or claim route to another account contains the holder's account id or handle (a test that greps every response fixture for them)**; the read answer is byte-identical for the holder and a stranger |
| 5 | **The claim in the app.** The header menu, the claim screen, its states and failure lines, Send to Someone, the Passport's Sites row, the `/site#` link and the page behind it, the claimed first line | App | `staff` until the build is in TestFlight, then `on` | Nothing new; a claimed thread reads as an unclaimed one | `ControlRules` and `SiteCommentRules` rows; a scripted client for every line of §4.3 and §4.4; nothing is looked up before the Value is copied; closing before that deletes the claim; signed out, then sign-in and cancel; `matrix.sh --quick` on the rows of comments §14 with the record on screen (SE, large text); VoiceOver order |
| 6 | **Hide, on the server.** The hides table, the visibility clause, `hidden_count`, the hidden list, `replies` with `hidden`, the hide routes | Server | `on`; power `hide` not in `claims_powers` (staff only), then in | The whole thread, nothing hidden (rule 2) | Hidden roots and replies leave `read`, `replies`, `get` and the index for a new build and stay for an old one; the shown count subtracts and the stored one never moves, through ban, unban and delete; `one` flags them; replies, likes and reports work on hidden comments; a non-holder, a paused claim, a waiting claim and an expired lease are refused; ending a claim returns every comment and takes no comment lock (a hide racing an end, 1,000 times); Plain's hold, remove and ban still win |
| 7 | **Hide, in the app.** Hide and Unhide, the hidden row and view | App | `on` | Unchanged | The row's count, the view, replies inside it, the motion, Reduce Motion, the matrix rows |
| 8 | **Off and Slow, self-service.** `owner_mode`, the precedence below Plain's switches, `can_turn_on`, `claims adopt-optout`; then Slow Mode, Turn Off and Turn On Comments in the app; the support page and the terms and privacy text of §5.7 | Server, then app | `on` | An owner's Off as `opted_out`, Slow as `slow`: both known to it | Every combination of Plain's and the owner's modes; Plain's answer wins when both closed; a claim never touches `comment_optouts`; no Turn On button under Plain's Off; paused keeps the mode until `effects_until`, ended opens it; 6 changes a day |
| 9 | **Pin.** Server, then app | Server, then app | `on` | The pinned comment in its normal place | Pin moves with unpin, hide, removal, expiry and the claim's end; never a hidden or removed comment; left out of `comments` only for a build that draws the pin |
| 10 | **The provider's name and its door** (§8 phase 1): the claim sentence names the DNS provider and Open GoDaddy opens its DNS page in a tab. One NS lookup through the same resolvers, kept on the host's row; the table of names and links lives on the server | Server, then app | `on` | Nothing | The table's vectors; unknown falls back; a link is only ever one of the table's fixed `https` addresses |
| 10b | **One-tap add** (§8 phase 2): Domain Connect at the providers that took Plain's template | Server (signing, the table), then app | Per provider, in the table | Nothing | §8.7's tests |
| 11 | Later, each only if owners ask: Hide All from a person; co-moderators; handing a claim to a colleague with its settings; the file proof (§2.4), which the owner decided against for now | | | | |

Steps 1 to 4 and 6 are server only and can land before any design work on the app. Steps 5 and
7's screens get the usual design round on contact sheets. The perf gate applies to steps 5, 7
and 9 (the sheet's first frame must not wait for the claims list). Each server step is one
deploy that can be undone by setting the switch back to `off`; no migration here drops or
rewrites a column.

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
| Caches | Google keeps an answer at most about six hours ([FAQ](https://developers.google.com/speed/public-dns/faq) [V]); Cloudflare three [S]; Quad9 twelve [S]. No resolver documents a cap for "no such name". §2.3's one-day TTL rule stands on its own |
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

| Phase | What | Cost | Tests |
|---|---|---|---|
| **1** (step 10) | Manual, made easy: the provider named from the name servers; its DNS page one tap away, in a tab; copy rows; looking with no button; each mistake named (§4.4, plus the TTL and wrong-provider cases) | **$0.** One more lookup per new claim | The table's vectors; every link in it is a fixed `https` address and nothing from DNS is ever opened or fetched; unknown falls back |
| **2** (step 10b) | One-tap: Plain's template merged; Cloudflare first, GoDaddy when it answers, others as they reply. Porkbun's own DNS Connect is **not** in this phase: it is a different mechanism (a signed request listing records, which can replace records and removes a conflicting CNAME), and needs its own short design first: one TXT only, no replace, a 30-minute value, its own secret, a fixed return address. Per provider, a row in the server's table turns it on; `claims easy <provider> on\|off` turns it off at once | **$0** in fees. An RSA key, a TXT record, a logo, some emails and waiting | The signature against the spec's vectors and Cloudflare's rule (`sig` last); a link only for the claimant's own live claim, 6 a day; **a link's value confirmed 31 minutes after it was made proves nothing**; `multiInstance`: two accounts apply the template to one test zone and both records stand; the callback changes no state whatever it carries; **a "success" callback with no record in DNS leaves the claim pending**; the template's data can only be `plain-site=` and 32 base32 characters; no route ever stores or returns a provider credential; one-tap off for a provider leaves the manual path whole |
| **3** | A paid wrapper, only if phase 2's numbers show many claims abandoned at providers with no button, and only one that never takes the person's DNS login | $0 to $29 a month (DoDomain today); Entri is out at any price | |

Old builds see none of it: the claim screen is new with step 5, and each addition here is a
field in the claim's answer (`provider`, `open_url`, `easy_url`) that a build without it
ignores.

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

