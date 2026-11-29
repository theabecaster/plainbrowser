#!/usr/bin/env node
// Seeds the LOCAL D1 database (`npm run seed`) with test data for the app lanes. It never touches
// a remote database: the wrangler call below always passes --local. Safe to run again: it
// replaces the seed rows and leaves other rows alone.
//
// Fixed ids, so the app can be pointed at them:
//   example.com                  site thread SeedSite01; page threads SeedStory1 (listed, replies,
//                                a deleted and a hidden message, hostile text), SeedQuiet1
//                                (unlisted), SeedLock01 (locked, listed), SeedGone01 (removed)
//   github.com/apple/swift       SeedRepo01 (listed page thread on a path-based site)
//   news.ycombinator.com         SeedHnItem (listed, no displayUrl: address not published)
//   blocked.example              blocked site, with SeedBlock1 hidden behind the block
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const now = Date.now();
const minutes = (n) => now - n * 60_000;

const users = [
  { id: "seed-user-ada", handle: "ada" },
  { id: "seed-user-bo", handle: "bo" },
  { id: "seed-user-cy", handle: "cy" },
  { id: "seed-user-gone", handle: "seed-deleted", deletedAt: minutes(10) },
];

// Each message: [author, body, minutes ago, options]. Seqs follow the order.
const threads = [
  {
    id: "SeedSite01", kind: "site", site: "example.com", pathKey: "", title: "Example Domain",
    displayUrl: "https://example.com/", listed: 0,
    messages: [
      ["ada", "Anyone else here for the whole site?", 300],
      ["bo", "Always.", 290],
      ["cy", "This domain is for use in documentation examples.", 200],
    ],
  },
  {
    id: "SeedStory1", kind: "page", site: "example.com", pathKey: "/2026/11/29/story",
    title: "A long story about examples", displayUrl: "https://example.com/2026/11/29/story", listed: 1,
    messages: [
      ["ada", "Great read. The second half is the best part.", 120],
      ["bo", "Agreed, the ending surprised me.", 110, { replyTo: 1 }],
      ["cy", "I wrote something here and took it back.", 100, { deleted: true }],
      ["gone", "A message from an account that was deleted.", 90],
      ["bo", "Reported enough times to be hidden behind a tap.", 80, { hidden: true }],
      ["cy", "<script>alert('escaped')</script> & \"quotes\" stay text.", 70],
      ["ada", "Right-to-left override: ‮olleh‬ stays inside its message.", 60, { replyTo: 1 }],
      ["cy", "Line one\nLine two", 5],
    ],
  },
  {
    id: "SeedQuiet1", kind: "page", site: "example.com", pathKey: "/quiet", title: "A quiet page",
    displayUrl: "https://example.com/quiet", listed: 0,
    messages: [["ada", "Only one person has posted here, so it is not listed yet.", 50]],
  },
  {
    id: "SeedLock01", kind: "page", site: "example.com", pathKey: "/locked", title: "A locked thread",
    displayUrl: "https://example.com/locked", listed: 1, state: "locked",
    messages: [["ada", "This thread was locked.", 400], ["bo", "Nothing more to add.", 390]],
  },
  {
    id: "SeedGone01", kind: "page", site: "example.com", pathKey: "/removed", title: "A removed thread",
    displayUrl: "https://example.com/removed", listed: 1, state: "removed",
    messages: [["bo", "This thread was removed by moderation.", 500], ["ada", "Removed.", 499]],
  },
  {
    id: "SeedRepo01", kind: "page", site: "github.com/apple/swift", pathKey: "/issues/1", title: "Issue 1",
    displayUrl: "https://github.com/apple/swift/issues/1", listed: 1,
    messages: [["ada", "A thread on a path-based site.", 30], ["cy", "Per repository, not all of GitHub.", 20]],
  },
  {
    id: "SeedHnItem", kind: "page", site: "news.ycombinator.com", pathKey: "/item?id=1", title: "Hacker News item",
    displayUrl: null, listed: 1,
    messages: [["bo", "This page's address is not published (displayUrl is null).", 15], ["ada", "Indeed.", 14]],
  },
  {
    id: "SeedBlock1", kind: "page", site: "blocked.example", pathKey: "/page", title: "Behind a block",
    displayUrl: "https://blocked.example/page", listed: 1,
    messages: [["ada", "The site opted out, so this never shows.", 600], ["bo", "Right.", 599]],
  },
];

const blockedSites = [{ site: "blocked.example", reason: "owner" }];

const sql = (v) => (v === null || v === undefined ? "NULL" : typeof v === "number" ? String(v) : `'${String(v).replaceAll("'", "''")}'`);
const hash = (site, pathKey) => createHash("sha256").update(`${site}\n${pathKey}`, "utf8").digest("hex");

const lines = [];
const threadIds = threads.map((t) => sql(t.id)).join(", ");
lines.push(`DELETE FROM messages WHERE thread_id IN (${threadIds});`);
lines.push(`DELETE FROM members WHERE thread_id IN (${threadIds});`);
lines.push(`DELETE FROM threads WHERE id IN (${threadIds});`);
lines.push(`DELETE FROM users WHERE id IN (${users.map((u) => sql(u.id)).join(", ")});`);
lines.push(`DELETE FROM blocked_sites WHERE site IN (${blockedSites.map((b) => sql(b.site)).join(", ")});`);

for (const u of users) {
  lines.push(`INSERT INTO users (id, handle, created_at, handle_changed_at, deleted_at) VALUES (${sql(u.id)}, ${sql(u.handle)}, ${minutes(1000)}, ${minutes(1000)}, ${sql(u.deletedAt)});`);
}
const userId = (name) => `seed-user-${name}`;

for (const t of threads) {
  const messages = t.messages.map(([author, body, ago, options = {}], i) => ({ seq: i + 1, author, body, at: minutes(ago), ...options }));
  const posters = new Set(messages.map((m) => m.author));
  const createdAt = messages[0].at;
  const lastAt = messages.at(-1).at;
  const live = messages.filter((m) => !m.deleted).length;
  lines.push(
    `INSERT INTO threads (id, kind, site, path_key, url_hash, display_url, title, listed, visibility, state, created_by, created_at, last_msg_at, last_seq, msg_count, poster_count) VALUES (` +
      [t.id, t.kind, t.site, t.pathKey, hash(t.site, t.pathKey), t.displayUrl, t.title, t.listed, "public", t.state ?? "live", userId(messages[0].author), createdAt, lastAt, messages.length, live, posters.size].map(sql).join(", ") +
      `);`,
  );
  for (const m of messages) {
    lines.push(
      `INSERT INTO messages (thread_id, seq, author_id, client_id, body, created_at, reply_to, deleted_at, hidden, removed_reason) VALUES (` +
        [t.id, m.seq, userId(m.author), `seed-${t.id}-${m.seq}`, m.deleted ? null : m.body, m.at, m.replyTo ?? null, m.deleted ? m.at + 1000 : null, m.hidden ? 1 : 0, null].map(sql).join(", ") +
        `);`,
    );
  }
  for (const name of posters) {
    const first = messages.find((m) => m.author === name);
    lines.push(`INSERT INTO members (thread_id, user_id, role, joined_at, first_seq) VALUES (${sql(t.id)}, ${sql(userId(name))}, ${sql(name === messages[0].author ? "owner" : "member")}, ${first.at}, ${first.seq});`);
  }
}
for (const b of blockedSites) {
  lines.push(`INSERT INTO blocked_sites (site, reason, created_at) VALUES (${sql(b.site)}, ${sql(b.reason)}, ${now});`);
}

const dir = mkdtempSync(join(tmpdir(), "plain-chat-seed-"));
try {
  const file = join(dir, "seed.sql");
  writeFileSync(file, lines.join("\n") + "\n");
  execFileSync(join(root, "node_modules", ".bin", "wrangler"), ["d1", "execute", "DB", "--local", `--file=${file}`], { cwd: root, stdio: "inherit" });
  console.log(`Seeded ${threads.length} threads on ${new Set(threads.map((t) => t.site)).size} sites.`);
} finally {
  rmSync(dir, { recursive: true, force: true });
}
