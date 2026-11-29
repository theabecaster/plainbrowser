# Site chat: the wire contract (v1)

The app and the server are built in parallel against this file. Change it first, then the code.
Plan and reasons: `docs/research/site-chat.md`.

## Basics

- Base: `https://<CHAT_HOST>/v1`. `CHAT_HOST` is configuration on both sides (not chosen yet).
- JSON, UTF-8. Times are integers, milliseconds since 1970. Field names are camelCase.
- Unknown fields are ignored by both sides. A missing optional field equals `null`.
- Errors: an HTTP status and `{"error":{"code":"<code>"}}`. The app shows its own words for each
  code, never server text. Codes: `not_found`, `ineligible`, `blocked_site`, `removed`,
  `unauthorized`, `rate_limited` (with a `Retry-After` header, seconds), `too_long`, `held`,
  `bad_request`.
- Read requests carry no credentials and no cookies. The server keeps no IP log for them.

## Keys (built by the app, checked by the server)

- `site`: the site key, lowercase ASCII (punycode), e.g. `nytimes.com`, `alice.github.io`,
  `github.com/owner/repo`. Server check: `^[a-z0-9.-]{1,253}(/[A-Za-z0-9._~@-]{1,100}){0,2}$`,
  no leading or trailing dot. In a URL path the site is percent-encoded as one segment.
- `pathKey`: the page key, a path with an optional kept query, e.g. `/2026/11/29/story`,
  `/watch?v=abc`. The site thread's `pathKey` is the empty string. At most 2048 bytes.
- `urlHash`: lowercase hex of `SHA-256(utf8(site + "\n" + pathKey))`.
  Vector: site `example.com`, pathKey `/a` → SHA-256 of the 14 bytes `example.com\n/a`.
- Thread `id`: 10 characters of `[0-9A-Za-z]`, random, made by the server.

## Objects

```
ThreadSummary { id, kind: "site"|"page", site, title: string?, displayUrl: string?,
                lastMessageAt: int, messageCount: int, posterCount: int }
Thread        = ThreadSummary + { state: "live"|"locked"|"removed", listed: bool, createdAt: int }
Author        { id: string, handle: string }
Message       { seq: int, author: Author?, body: string?, createdAt: int, replyTo: int?,
                deleted: bool, hidden: bool }
```

- `author` is null for a deleted account. `body` is null when `deleted` is true.
- `hidden` means reports put it behind a tap; `body` is still sent.
- `seq` starts at 1 and rises by one per thread. `replyTo` names a top-level message's `seq`.
- `displayUrl` is null for a page whose address must not be published.

## Read

### `GET /v1/s/{site}`

What a tap on Chat sends. It names the site only.

```
200 { site, state: "open"|"blocked",
      siteThread: ThreadSummary?,
      threads: [ThreadSummary],          // listed page threads, newest activity first, at most 50
      pageHashes: [ { h: urlHash, id } ] // every live page thread on the site, listed or not
    }
```

- `Cache-Control: public, max-age=60`. A site with nothing answers 200 with nulls and empty lists.
- `state: "blocked"` (the owner opted out, or a blocked category): everything else is empty.
- The app hashes its own page key and looks it up in `pageHashes`. The server never gets the page.

### `GET /v1/t/{id}?before=<seq>&limit=<n>`

```
200 { thread: Thread, messages: [Message], hasMore: bool, here: int }
```

- Without `before`: the newest `limit` messages (default and maximum 50), ascending by `seq`.
- With `before`: the `limit` messages just under that `seq`.
- `here` is the count of open live connections (0 until the count ships).
- A removed thread answers 410 `removed`. An unknown id answers 404 `not_found`.

### `GET /v1/t/{id}/live?after=<seq>` (WebSocket)

Opened only while the thread is on screen. The server first sends every message after `after`,
then live frames. Frames are JSON text:

```
{ "type": "message", "message": Message }
{ "type": "deleted", "seq": int }
{ "type": "hidden",  "seq": int, "hidden": bool }
{ "type": "here",    "count": int }           // on connect and when the count changes
{ "type": "state",   "state": "live"|"locked"|"removed" }
```

- The app sends no JSON frames in v1, only protocol pings (every 30 s).
- On a drop the app reconnects with the last `seq` it has: 1 s, 2 s, 5 s, 15 s, then every 30 s,
  and stops when the thread leaves the screen.

### `GET /t/{id}` (HTML, not under `/v1`)

The share link. A server-rendered, read-only page: site, page title, a link to the original page,
the messages, "Open in Plain" (`plainbrowser://t/<id>`), an App Store link. Open Graph tags hold
the site, the title and a count, never message text. A Smart App Banner carries
`app-argument=plainbrowser://t/<id>`.

## Write (phase 2; the shapes are fixed now so storage fits)

All need `Authorization: Bearer <session>`.

```
POST   /v1/threads              { kind, site, pathKey, urlHash, displayUrl?, title?, body, clientId }
                                → 200 { thread: Thread, message: Message }   // existing thread: joins it
POST   /v1/t/{id}/messages      { body, clientId, replyTo? } → 200 { message: Message }
DELETE /v1/t/{id}/messages/{seq}                             → 204
POST   /v1/t/{id}/reports       { seq?, reason }             → 204
PUT    /v1/blocks/{userId}  /  DELETE /v1/blocks/{userId}    → 204
```

- `clientId` is a UUID made by the app; a repeat returns the first result and posts nothing.
- `body`: 1 to 500 characters after trimming.
- Auth, account, "your threads" and push endpoints are specified with phase 2.
