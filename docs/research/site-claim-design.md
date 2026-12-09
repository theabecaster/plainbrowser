# Site claims: a site's owner manages its comments

Status: **design only, for after 1.0** (branch `site-claim-design`, 2026-12-09). No app or server
code exists for it. Owner's ask, 2026-12-09: "we should have a way for users to claim a page
domain so they can manage the comments themselves; this one will take some good design; I think
the best way is with some sort of DNS record verification, but this needs to be properly thought
of and designed."

Read with `docs/research/site-comments.md` (the feature this extends; its section numbers are
cited as "comments §n"), `docs/messages-moderation.md` and `docs/messages-api.md` §16a.

## The design in short

1. A **claim** ties one thread (one host key, exactly as Site Comments keys threads) to one Plain
   account. No claim covers another host.
2. It is proven by one DNS record: `TXT` at `_plain.<host>`, value `plain-site=<handle>.<token>`.
   The token is random, made for that account and that host, so nobody else can reuse the record.
3. Plain's server reads the record through three public DNS services over HTTPS and needs two to
   agree. It never contacts a host a user names. DNS only at first; no file on the site.
4. The app shows the record, each part copyable, and checks by itself. Nobody presses Verify.
5. The record must stay. Plain looks every day. When it is gone the claim pauses at once (no
   powers, no mark) and ends after 7 days.
6. The zone decides disputes: whoever can delete the other's record wins, after a day's notice.
7. A site owner can: carry a mark on their own comments, **hide** a comment, pin one, slow the
   thread, turn it off. Nothing else.
8. **Hidden is not gone.** A hidden comment leaves the thread and sits one tap away under "3
   Hidden by nytimes.com". An owner can demote criticism, never erase it. Only Plain removes.
9. The owner gets nothing private: no identities, no reports, no reporters, no editing, no bans.
10. Everything an owner does is logged, shown, and undone when the claim ends.
11. Plain stays the moderator (App Review 1.2). Report and Block stay on every comment, the
    owner's too. Plain can revoke any claim.
12. Cost: one small HTTPS request per claimed host per day. About $0.30 a month at 100,000 hosts.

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
| People | Tokens "accidentally left behind after owners have moved on" (Google, above). Stolen DNS logins were used to change records in 2019 ([CISA ED 19-01](https://www.cisa.gov/emergency-directive-19-01) [S]). Agencies and developers often hold a small business's DNS [M] | Whoever writes the zone holds the claim, for as long as his record stays. Name the holder in public, tell him when the record goes, let the zone's current writer replace him |
| A server made to fetch | A name can resolve to a safe address for the check and an inner one for the connection; redirects lead inside; `::ffff:` and `::` forms slip past filters ([OWASP](https://cheatsheetseries.owasp.org/cheatsheets/Server_Side_Request_Forgery_Prevention_Cheat_Sheet.html) [V], [Ayer, 2019-12-20](https://www.agwa.name/blog/post/preventing_server_side_request_forgery_in_golang) [V]) | The DNS design below never connects to a user-named address. The rules for a file fetch are written down for the day one is added (§2.4) |
| Owner powers used to censor | Fashion Nova hid reviews under four stars and paid $4.2M ([FTC, 2022-03](https://www.ftc.gov/news-events/news/press-releases/2022/03/ftc-finalizes-order-fashion-nova-over-allegations-it-blocked-negative-reviews) [S]). Fraudsters claim Google Business Profiles and lock the owner out ([BBB](https://www.bbb.org/article/scams/26465-bbb-scam-alert-dont-let-scammers-steal-your-google-business-profile) [S]). Trustpilot now shows how many reviews a business flagged ([Trustpilot](https://corporate.trustpilot.com/legal/for-everyone/action-we-take) [S]). Reddit shows "[removed]" for a moderator's removal ([The Markup, 2021-12-16](https://themarkup.org/news/2021/12/16/the-shadows-of-removed-posts-are-hiding-in-plain-sight-on-reddit) [S]). X lets a post's author hide replies, which anyone can still open [M] | Show what the owner did, in the thread. Keep hidden comments reachable |

Site Comments' own history points the same way (comments §3): Third Voice and Genius were fought
by site owners who had no say; Google Sidewiki let owners claim the first comment.

### 1.5 What Plain takes from this

1. DNS TXT at an underscore label, bound to the account, kept in place, read again every day.
2. No CNAME, no apex record, no file in the first version.
3. Agreement between independent resolvers that validate DNSSEC.
4. The proof gives only powers that can be undone, so a wrong proof costs little.
5. Leftover records are the known weak point: name the holder in public and let the zone's
   writer replace him.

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
- A host on Plain's own list `claim-denied-hosts.txt` (owner-maintained, as
  `blocked-hosts.txt`), which starts with shared DNS services where strangers can add records
  under one name (dynamic DNS providers).

The list is the copy inside `golang.org/x/net/publicsuffix`, which the server already depends on
(dated 2026-02-06 in v0.58.0). It is used for these two things only: refusing public suffixes, and
finding the registrable domain so the app can show the record's short name (§4). A stale list
makes a wrong short name or lets one new suffix through; it never widens a claim.

**User-content hosts.** `alice.github.io` is Alice's site, but she cannot write DNS for it, so
she cannot claim it in the first version. She can with a custom domain. See §2.4.

### 2.2 Who holds it

- **One Plain account.** The account is the site's voice in the thread. A business uses one
  account; Plain has no organization accounts.
- **Co-moderators** come later (§3.3, step 9), named by handle, with the power to hide only.
- A banned account, or a deleted one, holds nothing: its claims end at once.
- Whoever holds the account holds the claim. Passkeys and Sign in with Apple are its protection,
  as for everything else in the account.

### 2.3 The proof

One DNS record, shown by the app:

| Part | Value | Example for `nytimes.com`, account `@nyt` |
|---|---|---|
| Type | `TXT` | `TXT` |
| Name | `_plain` before the host | `_plain.nytimes.com` (in most panels: `_plain`) |
| Value | `plain-site=<handle>.<token>` | `plain-site=nyt.k7f3m2qx9d4hvw8zr5tn6pb1cy0jgsae` |

- **The token** is 20 random bytes from the system's generator, written as 32 lowercase base32
  characters (160 bits). The server makes it when the claim is started and stores it on the
  claim's row: one token per account and host. Another account that starts a claim for the same
  host gets a different token, so copying someone's published record proves nothing.
- **The handle is in the value on purpose.** The person who adds the record (often an agency or
  an IT desk, asked by mail) sees which account gets the site, and so does anyone who reads the
  zone later. It is the handle at the moment the claim was started; the server stores the whole
  value and always compares the whole value, so a later handle change needs no new record.
- **Lowercase letters, digits, `=`, `.`, `-`, `_` only**, about 60 bytes: it survives panels that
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

### 2.4 A file on the site: not in the first version

Decided: **DNS is the only proof at first.** A `/.well-known/` file is weaker in three ways the
research shows (§1.4): a taken-over subdomain can serve it; on a shared host the list of "who owns
which name" is nobody's promise; and it makes Plain's server connect to addresses a stranger
picks. Site builders that non-technical owners use (Squarespace, Wix, Shopify, GoDaddy) offer a
TXT field and no way to place a file, so the file would help mostly developers.

It has one real use: sites on hosts where the user controls files and never DNS
(`alice.github.io`, `alice.pages.dev`). If the owner wants those (decision 2), the rules are
fixed here so they are not improvised later:

- Only for a host exactly one label under a suffix on Plain's own short list
  (`claim-file-suffixes.txt`: suffixes Plain checked by hand, where each subdomain is one
  customer and the customer cannot serve files for another). Never the PRIVATE section wholesale.
- `https://<host>/.well-known/plain-site.txt`, body exactly the value of §2.3, `text/plain`, at
  most 512 bytes read, status 200.
- **No redirect is followed, ever.** HTTPS only, port 443, certificate valid for the host.
- The server resolves the host through the same three resolvers, refuses unless every A and AAAA
  answer is a public address, then connects to one checked address itself (`net.Dialer.Control`
  refuses anything else at connect time): no loopback, private, link-local, CGNAT, multicast,
  unspecified, IPv4-mapped or NAT64 forms. No proxy from the environment, no cookies, no
  `Authorization`, a fixed `User-Agent`, 5 s in all, one connection per check, at most 2 running
  at once on the whole server.
- Same daily re-check, same pause and end.

### 2.5 How the server checks

**Where it asks.** Three public resolvers, over DNS-over-HTTPS in the standard wire format (RFC
8484), built with `golang.org/x/net/dns/dnsmessage` (already in the server's modules, no new
dependency):

- `https://cloudflare-dns.com/dns-query`
- `https://dns.google/dns-query`
- `https://dns.quad9.net/dns-query`

(Google's endpoint checked 2026-12-09; the other two are to be confirmed when built.)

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
| `found` | The value is there (§2.3 steps 1 to 3) |
| `absent` | The name does not exist, has no TXT, or has TXT without this claim's value |
| `alias` | A CNAME is in the answer |
| `broken` | SERVFAIL, a timeout, an HTTP error, too large, unreadable |

- **Confirmed there:** at least two `found`, and no `absent` or `alias`.
- **Confirmed gone:** at least two `absent` or `alias`, and no `found`.
- Anything else is **unknown**: nothing changes, and the next check comes sooner.

Limits of one check: the three requests run side by side; 3 s each, 4 s in all; no retry inside a
check; 16 KB read per answer; at most 8 checks running at once on the server.

**One lookup per host, not per claim.** All claims on a host read the same name, so the job
fetches the name once and applies the answer to every claim on it. Twenty accounts starting a
claim on one site cost what one costs.

**When it looks.**

| Claim is | Looks | With |
|---|---|---|
| Just started | Not before the app says the person came back to Plain, or 5 minutes, whichever is first. Why: a look before the record exists gets "no such name" cached for up to hours (§1.4) | One resolver, in turn; a `found` is confirmed with all three at once |
| Pending | Then at 15 min, 30 min, 1 h, every 2 h until 72 h, every 12 h until day 7. Each time the app's claim screen comes to the front, at most once in 30 s and 30 times a day | Same |
| Pending for 7 days | Ends ("Plain stopped looking.") | |
| Active | 1 hour after it became active (a claim won through a short hijack dies here), then every 24 h, give or take 2 h so the load is spread | One resolver, in turn. Anything but `found`: all three |
| Paused | Every 6 h | All three |
| Waiting (§2.6) | Every 24 h | One, then three |
| Unknown result | Again in 1 h. Unknown for 14 days in a row counts as gone | All three |

**Rate limits** (moderation §4.2's counters):

| Limit | Value |
|---|---|
| Claims started, per account | 3 a day; 1 a day for an account under 7 days old |
| Open claims (pending or waiting), per account | 5; 1 under 7 days old |
| Claims held (active or paused), per account | 20 (more through Plain) |
| "Look now" from the app, per claim | 1 in 30 s, 30 a day |
| Lookups for one host, all accounts | The job's schedule above, plus at most 6 an hour from "look now" (answers are shared for 60 s) |
| Lookups, whole server | 300,000 a day. Over it, pending claims wait; active claims' daily checks go first |
| Owner actions (hide, unhide, pin), per claim | 120 an hour |

### 2.6 How long it lasts, and who wins

| State | Means | Powers, mark |
|---|---|---|
| `pending` | Started; the record has not been seen | None |
| `active` | The record was confirmed; this account holds the thread | All of §3 |
| `waiting` | This account's record is confirmed, but another account holds the thread | None |
| `paused` | Was active; the record is confirmed gone | **None, no mark.** What was set stays in force |
| `ended` | Over, for good. Reasons: `released`, `expired`, `lapsed`, `replaced`, `revoked`, `account_deleted`, `banned` | None; what was set is undone |

- **Only one claim per host is `active` or `paused`.**
- **Gone means paused at once.** No grace period with powers: an account that lost the domain
  cannot act for a single day longer than the next check. The holder gets one push ("Plain can't
  find nytimes.com's record.") and the claim's screen says the same.
- **Paused for 7 days, then ended (`lapsed`).** If the record comes back within the 7 days (a
  DNS move that dropped it), the claim is active again by itself, same token, nothing to redo.
- **While paused, what the owner set stays**: hidden comments stay hidden, the pin stays, slow
  and off stay. Why: a DNS accident must not unhide 200 comments and reopen a thread for a week
  and then hide them again. The cost: a domain's former owner keeps a thread off for at most 7
  more days, or 1 day if the new owner claims it (next point).
- **When a claim ends, everything it set is undone** in the same transaction: hidden comments
  return, the pin goes, the mode is open again, co-moderators are dropped. The log stays. The
  next holder starts clean. Why: the settings belonged to someone who no longer speaks for the
  site, and a hide is a site owner's taste, not Plain's judgement. Comments that broke Plain's
  rules were removed by Plain and stay removed.
- **Two claimants: the zone decides.** A second account can always start a claim on a claimed
  host. When its record is confirmed it is `waiting`, and its screen says: "@nyt manages this
  site. Remove its record and nytimes.com is yours in a day." Both records sit at the same name;
  whoever can delete the other's is the one who controls the zone. When the holder's record is
  confirmed gone and a waiting claim's record is confirmed there, the holder is paused and, 24
  hours later (checked again with all three), `replaced`. The oldest waiting claim becomes
  active. The 24 hours are the holder's notice. With no holder, the first confirmed claim is
  active; of two confirmed in the same check, the one started first.
- **A domain that changed hands** is the same case: the new owner's zone does not hold the old
  record, the old claim pauses at its next check, the new owner claims.
- **Giving it up:** Stop Managing in the app (`released`), or deleting the record.
- **Handing it to a colleague** is step 9: without it, the colleague claims with their own record
  and the old one is deleted, and the thread starts clean.

### 2.7 Disputes and Plain's override

| Case | Answer |
|---|---|
| Two people both say it is theirs | The zone decides (§2.6). Plain does not judge papers |
| A big site's staff says "we never asked for this" | Someone who can write their DNS did. They delete the record (the claim pauses at the next check) or write to Plain, which revokes and can deny the host |
| A trademark holder objects to a claim on someone else's domain | The mark says only "this account controls this domain". A complaint about the domain is a domain dispute (UDRP, a court); its result changes the DNS, and the claim follows. Plain revokes on a court order, and for impersonation under rule 8 |
| An owner hides every critic | Allowed, and shown (§3.2). Plain steps in when hiding is used to harass a person, or on its own judgement |
| A claim made with a stolen DNS login | The real owner deletes the record; Plain revokes on request. All it did is undone when it ends |

Plain's commands (`plain-server`, each writes `ops_log`):

| Command | Does |
|---|---|
| `claims list [--host <host>] [--account <@handle>]` | Claims and their state |
| `claims show <host>` | The claim, its checks and its log (§5.4) |
| `claims revoke <host> [--deny] --note <text>` | Ends the active or paused claim (`revoked`). `--deny` also puts the host on the denied list |
| `claims deny <host> add\|remove --note <text>` | The denied list |
| `claims grant <host> <@handle> --note <text>` | Makes an active claim without a record, for a site Plain verified another way (a public-suffix operator, a host without DNS). Never re-checked by the job; listed by `claims list --granted` for the owner's own review |
| `comments host`, `comments optout`, `comments mode` | Unchanged, and **always stronger** than a site owner's setting (§3.1) |

Every new active claim sends the owner the same kind of push as a report ("New site claim",
shared 10-minute cap). Plain does not approve claims beforehand: DNS control of a host is control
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
| 1 | **The mark** | The owner's comments and replies carry `checkmark.seal.fill` after the handle. The thread's first line names the handle | Passing as the site. Answer: that is what the proof is for; a mark exists only while the claim is active |
| 2 | **Hide / Unhide** | A hidden comment (and, for a top-level one, its sub-thread) leaves the thread and its counts, and is listed under one row at the top: "3 Hidden by nytimes.com". A tap opens them, readable by everyone, with Like, Report, Copy Text and Send in Messages. No new replies under a hidden comment. Unhide puts it back | Burying criticism. Answer: it stays one tap away, the count is on the thread's first screen, every hide is logged, and all of it returns when the claim ends |
| 3 | **Off / On** | The existing opt-out, now self-service: "This site's owner turned off Site Comments." Comments are kept, hidden, and return with On | Silencing a live discussion. Already the owner's decision of 2026-12-04; now it needs a proof instead of an email |
| 4 | **Slow** | The existing slow mode: one comment per person per 10 minutes | Little: it applies to everyone, the owner too |
| 5 | **Pin one** | One visible top-level comment shows first, with `pin.fill`. Anyone's comment, the owner's too | A pinned ad or a pinned scam link after a stolen claim. Answer: one pin, reportable like any comment, gone when Plain removes the comment or the claim ends |
| 6 | **Hide All from a person** (later) | That person's future comments on this thread arrive hidden | A standing mute of one critic. Same answer as Hide: readable under the hidden row. It is not a block: the person can post, and is never banned anywhere |
| 7 | **See what was reported** (later) | A filter in the hidden view: comments on this thread with an open report, the category only | Learning who reported. Answer: never the reporter, the note or the count; not for reports on the owner's or a co-moderator's own comments; shown 1 hour after the report at the earliest, so timing does not point at a person |
| 8 | **Co-moderators** (later) | Up to 3 accounts, named by handle, who accept. They can hide and unhide. No mark, no pin, no mode, no naming others | A hired hand hiding for the owner. Each hide is logged under the account that did it |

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
- Other people's words: no editing, no editing by deleting-and-reposting under the mark.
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
| Claimed | "Public comments from people who use Plain. @nyt speaks for nytimes.com and can hide comments." |
| Claimed, with hidden comments | The same, then the row "3 Hidden by nytimes.com" (footnote semibold, ink secondary, 44 pt, a `chevron.forward`) |
| Paused | The unclaimed line. The hidden row stays while anything is hidden |

The count is the whole transparency report: a thread with "41 Hidden by acme.com" says what it
needs to. No log screen, no badge, no explanation.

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
  app (the host in the fragment, as `/c#`). The line in the privacy text that says a site's owner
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
  Value     plain-site=nyt.k7f3m2qx9d4h…          [copy]

  [ Send to Someone ]

  ◌  Waiting for the record.
```

- **The sentence names the provider** when Plain knows it: the server reads the domain's name
  servers once and matches a short table (GoDaddy, Namecheap, Cloudflare, Squarespace, Wix,
  Google, Route 53, IONOS, OVH, Gandi, Hover, Porkbun). Unknown: "Add this record where
  nytimes.com's domain is managed. Plain will find it."
- **Three rows, each copies on a tap** (`doc.on.doc`; the toast "Copied"). Name shows the short
  form the panel wants (`_plain`, or `_plain.blog` for `blog.example.com`); its menu also offers
  Copy Full Name (`_plain.blog.example.com`). The value is cut in the middle on screen and copied
  whole.
- **Send to Someone** opens the share sheet with plain text, for the person who holds the DNS:

  ```
  Please add this DNS record for nytimes.com.
  Type: TXT
  Name: _plain
  Value: plain-site=nyt.k7f3m2qx9d4hvw8zr5tn6pb1cy0jgsae
  It lets the Plain account @nyt manage nytimes.com's comments in Plain. https://plainbrowser.com/site
  ```

  The last line is there for the reader's protection: it says what the record gives, and to whom.
- **The status line** is the only thing that changes: a quiet spinner and "Waiting for the
  record."
- No Verify button. The app asks the server to look when the screen comes back to the front (the
  person went to their provider and returned), and the server keeps looking for 7 days (§2.5).
  Done closes the sheet; the claim goes on.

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
| The value at `<host>` itself, not at `_plain` | "The record is at the wrong name. Its name is _plain." |
| The value at `_plain.<host>.<domain>` (the panel doubled the name) | "The record's name is doubled. Enter only _plain." |
| TXT at `_plain` with another value from this account's older claim, or a cut or changed value | "The record's value doesn't match. Copy it again." |
| A CNAME | "_plain points somewhere else. Remove that, then add the TXT record." |
| Resolvers fail | "Plain can't read nytimes.com's records right now." |
| 7 days passed | "Plain stopped looking." with **Start Again** (a new claim, a new value) |
| Another account holds it, this record confirmed | "@nyt manages this site. Remove its record and nytimes.com is yours in a day." |
| A public suffix or denied host (before any record is shown) | "This site can't be claimed." |
| A limit | "You can add another site tomorrow." |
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
  Site Comments." **Turn On Comments**.
- The holder's own comments show the mark. Nothing else changes: the composer, likes, replies
  and reports work as for everyone.
- **The hidden view** (everyone): a tap on "3 Hidden by nytimes.com" pushes a list inside the
  sheet, titled "Hidden by nytimes.com", the same rows without Reply. For the holder each has
  Unhide.

VoiceOver: the mark reads "site owner" after the handle; the hidden row "3 comments hidden by
nytimes.com, button"; the status line is a live region.

### 4.6 Strings, all new

| Where | Text |
|---|---|
| Header menu | "This Is My Site", "Slow Mode", "Turn Off Comments", "Your Site" |
| Claim screen | "Your Site", "Add this record at GoDaddy, where nytimes.com's domain is managed. Plain will find it.", "Add this record where nytimes.com's domain is managed. Plain will find it.", "Type", "Name", "Value", "Copy Full Name", "Send to Someone", "Copied", "Keep the record. Plain checks it every day.", "Stop Managing", "Start Again" |
| Status | The lines of §4.3 and §4.4 |
| Thread | "@nyt speaks for nytimes.com and can hide comments.", "1 Hidden by nytimes.com", "3 Hidden by nytimes.com", "Hidden by nytimes.com" |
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
  account_id    uuid NOT NULL,              -- no foreign key, as the comment tables
  record_value  text NOT NULL,              -- 'plain-site=<handle>.<token>', compared whole
  method        text NOT NULL DEFAULT 'dns',  -- dns | granted
  state         text NOT NULL,              -- pending | active | waiting | paused | ended
  end_reason    text,
  owner_mode    text NOT NULL DEFAULT 'open',  -- open | slow | off, the holder's setting
  pinned        uuid,                       -- a comment id, or null
  created_at    timestamptz NOT NULL,
  confirmed_at  timestamptz,                -- the record was first confirmed
  active_at     timestamptz,
  last_found_at timestamptz,
  gone_since    timestamptz,                -- first confirmed gone, cleared when found
  unknown_since timestamptz,
  ended_at      timestamptz
);
CREATE UNIQUE INDEX site_claims_holder ON site_claims (host) WHERE state IN ('active','paused');
CREATE UNIQUE INDEX site_claims_open   ON site_claims (host, account_id) WHERE state <> 'ended';
CREATE INDEX site_claims_account ON site_claims (account_id) WHERE state <> 'ended';

-- One row per host with a live claim: the schedule and the last answer, shared by its claims.
CREATE TABLE site_claim_hosts (
  host        text PRIMARY KEY,
  next_check  timestamptz NOT NULL,
  resolver    smallint NOT NULL DEFAULT 0,  -- whose turn it is
  checked_at  timestamptz,
  dnssec      boolean                       -- the last confirmed answer was validated
);
CREATE INDEX site_claim_hosts_due ON site_claim_hosts (next_check);

-- The holder's hides. The comment's own state (visible, held, removed, deleted) is untouched.
CREATE TABLE site_claim_hides (
  comment_id  uuid PRIMARY KEY REFERENCES comments(id) ON DELETE CASCADE,
  claim_id    uuid NOT NULL,
  by          uuid NOT NULL,                -- the holder, or later a co-moderator
  at          timestamptz NOT NULL
);
CREATE INDEX site_claim_hides_claim ON site_claim_hides (claim_id);

CREATE TABLE site_claim_log (
  id          bigserial PRIMARY KEY,
  at          timestamptz NOT NULL,
  claim_id    uuid NOT NULL,
  host        text NOT NULL,
  actor       uuid,                         -- null: the job or plain-server
  action      text NOT NULL,                -- started | confirmed | active | waiting | paused |
                                            -- resumed | ended | hide | unhide | pin | unpin | mode
  comment_id  uuid,
  detail      text                          -- end reason, mode, the three answers of a check
);
CREATE INDEX site_claim_log_host ON site_claim_log (host, id);

CREATE TABLE site_claim_denied (host text PRIMARY KEY, note text, at timestamptz NOT NULL);
```

`comment_hosts`, `comment_optouts` and `settings.comments_mode` stay Plain's own and are not
written by any claim route.

### 5.2 The visibility rule, extended

Comments §11's one rule gains one clause and one mode source:

- A comment is **hidden by the site** when it, or its root, has a row in `site_claim_hides`. Rows
  exist only for a claim that is active or paused (ending a claim deletes them), so the read is
  one left join, no state check.
- `read`, `replies`, `get` and the index leave hidden comments out. `read` adds `hidden_count`.
  A new route lists them. `one` returns a hidden comment with `hidden: true`, so a card sent in
  Messages still opens it, in the hidden view.
- Posting a reply under a hidden root, or to a hidden reply: `404 not_found`, as for any parent
  that is not readable. Like and report work.
- **Mode.** Today's precedence is `global_off`, `opted_out`, `off`, `read_only`, `slow`, `open`.
  The holder's `owner_mode` of an active or paused claim joins it: `off` answers as `opted_out`
  (the same sentence in the app), `slow` as `slow`. The strictest wins, Plain's first.
- **An opted-out host that gets claimed.** The row in `comment_optouts` came from an email; the
  claim is a stronger proof from the same party. When a claim becomes active on such a host, the
  server moves the opt-out into the claim (`owner_mode = off`, the row deleted, both logged), so
  the holder's Turn On Comments works and nothing changes for readers until then.

**Old apps** (1.0, before this feature) read the same routes: they do not show hidden comments,
the hidden row or the mark, and they show `opted_out` and `slow` as today. So a hide works for
them, without its trace. Accepted for the weeks until they update; the count is still one tap
away in a current app.

### 5.3 Routes

All new routes need a bound session except the one read. Hosts go in bodies, never in paths, as
comments §5 requires.

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `POST /v1/sites/claims` | bound | `host` | `201` or `200` the claim: `{id, host, state, record: {type, name, full_name, value}, provider?, problem?, paused_until?, holder?}`. The account's open claim for the host is returned if there is one. `400 bad_host`; `403 not_claimable` (public suffix, denied); `429 rate_limited` |
| `GET /v1/sites/claims` | bound | | `200` `{claims}`: every claim of the account that is not ended, and those ended in the last 30 days. It names no host the account is reading |
| `POST /v1/sites/claims/{id}/check` | bound, the claimant | | `200` the claim after one look now (or the shared answer under 60 s old). Sets `problem`: `none_yet`, `wrong_name`, `doubled_name`, `wrong_value`, `alias`, `unreadable`. `429` over the limit |
| `DELETE /v1/sites/claims/{id}` | bound, the claimant | | `204`; ends it (`released`) |
| `PUT /v1/sites/claims/{id}/mode` | bound, the holder, claim active | `mode`: `open`, `slow`, `off` | `200` the claim |
| `PUT` / `DELETE /v1/comments/{id}/hide` | bound, the holder of the comment's host, claim active | | `200` `{hidden, hidden_count}`; repeats change nothing. `403 forbidden` for anyone else. A comment that is not `visible` or `deleted`: `404` |
| `PUT` / `DELETE /v1/comments/{id}/pin` | same | | `200`; the comment must be top-level, visible and not hidden |
| `POST /v1/comments/hidden` | none | `host`, optional `cursor` | `200` `{comments, next?}`: 30 hidden top-level comments, newest first, and hidden replies with their parent. Same visibility rule otherwise (state, expiry, bans, Plain's modes) |

`POST /v1/comments/read` gains, on the first page: `owner` `{account_id, handle}` (active claims
only), `hidden_count`, `pinned` (the comment, when it is readable).

The holder's own powers show in the app from `GET /v1/sites/claims` (fetched where the liked list
is fetched: when the sheet first opens in a run, signed in), not from the read, which stays
without an account. The server checks every action whatever the app shows.

**Locks.** After the existing order (the actor's `account_guard`, then `rate_counters`, then
`comments`): the `site_claims` row `FOR UPDATE`, then `site_claim_hides`. A hide takes the guard,
the comment (its root first), then the claim, and checks in that transaction that the claim is
active and its `account_id` is the caller. The job takes `site_claim_hosts` (`FOR UPDATE SKIP
LOCKED`), then the host's claims in id order, and never a comment lock until it ends a claim, when
it follows the same order.

### 5.4 The job

`check_site_claims`, on the runner's 60-second tick:

1. Take up to 200 hosts with `next_check <= now()`, oldest first, `SKIP LOCKED`.
2. For each, at most 8 at a time: one check (§2.5), then in one transaction apply the answer to
   every claim on the host: pending to active or waiting, active to paused, paused to active or
   ended, waiting to active, the 24-hour replacement, the 7-day and 14-day ends. Write the log
   rows. Set `next_check` from §2.5's table, with the jitter.
3. Queue the pushes (to the claimant; "New site claim" to Plain's owner).
4. Stop when the day's lookup budget is used, pending hosts first.

Also: `expire_site_claims`, daily, deletes ended claims and their log rows 400 days after they
ended, and drops `site_claim_hosts` rows without a live claim. Delete Account ends the account's
claims (`account_deleted`) and clears `actor` and `by` for that account in the log and hides. A
ban ends them (`banned`).

Health: the job joins the runner's health check; a count of hosts overdue by more than a day is
a line in `plain-server status`.

### 5.5 What the public sees

- That a host is claimed, and by which handle: the thread's first line and the mark.
- How many comments its owner hid, and the comments themselves.
- The pin.
- **Not** public: pending and waiting claims (nobody learns who is trying), the log, the times of
  checks, the record's value (it is in public DNS anyway, and useless to others).

### 5.6 Cost

One lookup is one small HTTPS request on a kept-alive connection: about 1 KB both ways.

| | 1,000 claimed hosts | 100,000 claimed hosts |
|---|---|---|
| Daily checks of active claims (1 resolver) | 1,000 | 100,000 |
| Re-asks with three (misses, about 1 %) | 30 | 3,000 |
| Pending claims (say 20 or 2,000 new a day, about 50 lookups each over a week) | 1,000 | 100,000 |
| **Lookups a day** | **about 2,000** | **about 200,000 (2.3 a second)** |
| Egress a month, at 1 KB each | 0.06 GB | 6 GB |
| Egress cost, at Railway's $0.05 per GB (docs read 2026-12-09) | under $0.01 | about $0.30 |
| Database | 1,000 small updates a day | 100,000 a day, about 1 a second |
| CPU and memory | not measurable | a few percent of one vCPU for TLS and parsing; no new instance |

These are estimates, to be measured in step 2. The hard ceiling of 300,000 lookups a day bounds
the worst case at about $0.45 a month of egress whatever anyone does. Nothing else is bought: no
resolver service, no second region, no queue. The public resolvers ask for nothing at this
volume; a `429` from one counts as `broken` and backs that resolver off for 10 minutes.

### 5.7 Privacy policy and terms: the sentences

**Privacy, in the Site Comments paragraph** (replacing its last sentence, "A site's owner can ask
Plain to turn Site Comments off for the site."):

> A site's owner can manage its comments: they prove the site is theirs by adding a record to its
> domain, and can then hide comments, pin one, slow the thread or turn it off. A comment the
> owner hides is not deleted: anyone can still open it under "Hidden by" the site. The owner sees
> what everyone sees, your handle and your comment, and nothing else: not who you are, not who
> reported a comment, not who read the thread. If you claim a site, Plain's server keeps the
> site's name with your account, the record's value, when Plain last found it, and a list of what
> you hid, pinned or switched; your handle shows on that site's comments as its owner's, and it is
> part of the record, which anyone can read in the site's DNS. The claim and its settings go when
> you stop managing the site or delete your account; the list of what was done is kept for 400
> days without your account.

**Privacy, in "Who else handles it":**

> To check a site's record, Plain's server asks three public DNS services (Cloudflare, Google and
> Quad9) for it by the site's name. They see the name of a site someone is claiming, never an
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
> - Do not use these controls to harass anyone or to pass as a site you do not speak for. Plain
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
| 2 | Start a claim for a victim's site and ask its IT desk to "add this record" | Possible, as with every DNS proof. Softened: the value and the message name the handle that gets the site; the thread names the holder in public; Plain's owner gets a push per new claim; the real owner deletes the record or writes to Plain; everything done is undone |
| 3 | Take over a dangling subdomain (a dead CNAME target) and claim its thread | Fails: serving the host does not publish `_plain.<host>` |
| 4 | A subdomain delegated (NS) or aliased to an expired domain, re-registered | Succeeds: the attacker now answers all DNS for that name and runs the site itself. Out of scope; the claim is the smallest of that site's problems. Ends when the DNS is fixed |
| 5 | A wildcard CNAME to someone else's zone answers `_plain.<host>` | Fails: an answer with a CNAME is never accepted |
| 6 | A wildcard TXT | No effect: only the exact value counts, and it is for one host |
| 7 | A shared DNS service where anyone adds names under one domain | The service's own name is on the denied list or is a public suffix. A customer's name under it is that customer's, unless the service lets strangers create `_plain.<customer>`: the same exposure ACME has; found cases go on the denied list and are revoked |
| 8 | Poison or hijack the path of one resolver | Fails: two must agree. Signed zones fail closed at all three |
| 9 | Hijack the site's name servers' addresses for a while (BGP) | Can win a claim while it lasts. The check 1 hour after activation and the daily checks end it; what it did is undone. Not defended further |
| 10 | Temporary access to the zone (a contractor, a stolen login) | Holds the claim while the record stays. Visible in the thread and in the zone, with the handle. The owner deletes it. Out of scope to prevent |
| 11 | A former employee's account holds the claim | The company deletes the record: paused at the next check, at most a day. A colleague's record replaces it in a day |
| 12 | The domain expires and someone else registers it | The old record is not in the new zone: paused within a day, ended in 7, or replaced 24 h after the new owner's record is confirmed |
| 13 | The domain is sold with its zone file intact | The old holder stays until the new owner deletes the record. The thread names the holder; the claim screen tells the new owner what to delete |
| 14 | Keep powers after losing the domain by making DNS fail (unknown, not gone) | Unknown for 14 days counts as gone. In those days the old holder keeps powers only if the name's servers answer nobody, which the new owner's servers do not |
| 15 | Keep a thread off or comments hidden after losing the domain | At most 7 days (the pause), 1 day once the new owner claims. Then undone |
| 16 | An owner hides all criticism | Possible, and shown: the count on the first screen, every comment a tap away |
| 17 | An owner pins a scam link, or replies with the mark to mislead | Reportable; Plain removes and can revoke. Links follow the same rules as everyone's (2 links, blocked hosts, no links in the first week) |
| 18 | An owner learns who a commenter or reporter is | Nothing in any answer goes beyond what a signed-out reader gets. No report data in version 1; the later filter never shows reporter, note or count |
| 19 | An owner targets one person | Hide All (later) only demotes. Harassment is rule 3: Plain revokes the claim |
| 20 | Hide and unhide in a loop to make noise or load | 120 actions an hour per claim; no push is sent for a hide |
| 21 | Make the server look up a great many names | 3 starts a day per account, 5 open; one lookup per host whatever the number of claimants; 300,000 a day for the whole server; active claims' checks go first |
| 22 | Make the server connect somewhere it should not | It connects to three fixed resolver names only. The answers are data, never followed |
| 23 | Slow name servers to tie up the job | 3 s per request, 8 checks at once, 200 hosts a tick; a slow host is `broken` and waits an hour |
| 24 | Fill a host with waiting claims to block the real owner | Waiting claims block nobody: the holder is whoever's record stands when the other's is gone. A waiting claim needs a record in the zone, so only the zone's writer can make one |
| 25 | Learn who is trying to claim a site | Pending and waiting claims are not public. The record in DNS shows the handle, to anyone who thinks to look, once the claimant publishes it |
| 26 | Steal the holder's Plain account | The thief holds the claim. Passkeys and Sign in with Apple; the record's removal ends it from the site's side |
| 27 | Plain's database is read | Tokens are public values; nothing secret is stored for claims |
| 28 | A look-alike domain's owner uses the mark to pass as the real site | The mark and the line name the host in ASCII, as the thread does. The thread of `nytirnes.com` is only seen by people on that site |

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

Each step ships by itself, behind nothing, and is useful or invisible without the next.

| # | Step | Ships | Tests (failing first where practical) |
|---|---|---|---|
| 1 | **Rules, pure.** Claimable hosts (public suffix, denied list), the record's name and short name, the value's format, the answer classifier (§2.3, §2.5) | Nothing visible. Go, with shared fixtures for the name and value so the app can show the record without asking | Vectors: every "none" host of comments §4, `co.uk`, `github.io`, `alice.github.io`, a denied host; short names for apex, `www`, two-level subdomains, IDN; joined and quoted TXT; CNAME in the answer; 17 records; 5 KB |
| 2 | **The resolver client and the check.** DoH wire format to three resolvers behind an interface; quorum; limits | Nothing visible. `plain-server claims probe <host>` prints the three answers | A fake resolver: every row of §2.5's tables, timeouts, `429` back-off, oversize, SERVFAIL, one liar among three, the daily budget. One live test against `plainbrowser.com`, run by hand, never in CI |
| 3 | **Claims on the server.** The migration, the claim routes, the job, the state machine, the log, pushes, `plain-server claims …`, Delete Account and ban | Plain can claim `plainbrowser.com` for the review account with `curl`. `read` answers `owner` | Each state move and each refused one; two claimants in every order; the 24-hour replacement; pause and resume with the same token; a dead token never works again; unknown for 14 days; every rate limit at and over; one lookup for 20 claimants; lock order under concurrency; Delete Account and ban end claims and clear the log's account |
| 4 | **The claim in the app.** The header menu, the claim screen, its states and failure lines, Send to Someone, the Passport's Sites row, the `/site#` link, the mark and the claimed first line | A site owner can claim a site and is marked in its thread. No powers yet | `ControlRules` and `SiteCommentRules` rows; a scripted client for every line of §4.3 and §4.4; signed out, then sign-in and cancel; `matrix.sh --quick` on the rows of comments §14 with the record on screen (SE, large text); VoiceOver order |
| 5 | **Hide.** The hides table, the visibility clause, `hidden_count`, the hidden route and view, Hide and Unhide | The first power | Server: hidden roots and replies leave `read`, `replies`, `get`, the index and counts; `one` flags them; no reply under one; like and report still work; a non-holder, a paused claim and a waiting claim are refused; ending a claim returns every comment; Plain's hold, remove and ban still win over a hide. App: the row's count, the view, the motion, Reduce Motion |
| 6 | **Off and Slow, self-service.** `owner_mode`, the mode precedence, the opt-out moved into a claim, Turn On Comments. The support page and the terms and privacy text of §5.7 | The owner's 2026-12-04 opt-out no longer needs an email | Every combination of Plain's and the owner's modes (strictest wins); an owner's On under Plain's Off changes nothing; the opt-out row's move, logged; paused keeps the mode, ended opens it |
| 7 | **Pin.** | One comment first | Pin moves with unpin, hide, removal, expiry and the claim's end; never a hidden or removed comment; old apps unaffected |
| 8 | **The provider's name** in the claim sentence (one NS lookup, a table) | Nicer first sentence | The table's vectors; unknown falls back |
| 9 | Later, each only if owners ask: Hide All from a person; the reported filter; co-moderators; handing a claim to a colleague with its settings; the file proof for hosts without DNS (decision 2) | | |

Steps 1 to 3 are server only and can land before any design work on the app. Step 4's screens
get the usual design round on contact sheets. The perf gate applies to steps 4, 5 and 7 (the
sheet's first frame must not wait for the claims list).

## Decisions for the owner

| # | Question | Recommendation |
|---|---|---|
| 1 | **Can a site owner make a comment disappear, or only move it one tap away?** | **One tap away** ("3 Hidden by nytimes.com"). It keeps Plain's threads worth reading, keeps Plain the only one who removes, and makes a wrong or stolen claim nearly harmless. The alternative (gone, with only a count) is what a site owner would prefer, and it turns every company's thread into its own |
| 2 | **DNS only, or also a file on the site?** | **DNS only** for the first version. The file helps mostly `github.io`-style sites, is the weaker proof, and makes the server fetch from addresses strangers pick. Add it later for a short hand-checked list of such hosts if people ask |
| 3 | **One claim per thread, or one per domain covering its subdomains?** | **One per thread**, matching how threads are keyed. The domain's DNS can add a record for each subdomain it wants |
| 4 | **When the record disappears: how long before the claim is lost?** | **Powers stop at once; the claim and its settings wait 7 days** for the record to return, 1 day if someone else has proven the site meanwhile |
| 5 | **Does Plain approve claims first?** | **No.** A push to you for each new claim, and `claims revoke`. Approval would put you between every site owner and their thread, for powers that are all undoable |

Everything else in this document is decided as written unless he objects.

## Review history

(Filled in after the adversarial review.)
