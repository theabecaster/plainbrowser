// The migration's constraints and the site queries' plans (migrations/0001_init.sql).
import { env } from "cloudflare:workers";
import { describe, expect, it } from "vitest";
import { HISTORY_SQL, SITE_SQL } from "../src/store";
import { addMessages, addThread, blockSite, threadId, uniqueSite } from "./fixtures";

interface Shape {
  kind: string;
  site: string | null;
  pathKey: string | null;
  urlHash: string | null;
  visibility: string;
  listed?: number;
}

function insert(shape: Shape): Promise<unknown> {
  return env.DB.prepare(
    `INSERT INTO threads (id, kind, site, path_key, url_hash, visibility, listed, created_at, last_msg_at)
     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1, 1)`,
  )
    .bind(threadId(), shape.kind, shape.site, shape.pathKey, shape.urlHash, shape.visibility, shape.listed ?? 0)
    .run();
}

const hash = () => crypto.randomUUID();

describe("threads: the id", () => {
  function insertId(id: string | null): Promise<unknown> {
    return env.DB.prepare(
      `INSERT INTO threads (id, kind, site, path_key, url_hash, visibility, created_at, last_msg_at)
       VALUES (?1, 'page', ?2, '/x', ?3, 'public', 1, 1)`,
    )
      .bind(id, uniqueSite(), crypto.randomUUID())
      .run();
  }

  it.each([
    ["null", null, /NOT NULL constraint failed/],
    ["nine characters", "abcdefghi", /CHECK constraint failed/],
    ["eleven characters", "abcdefghijk", /CHECK constraint failed/],
    ["punctuation", "abcde-ghij", /CHECK constraint failed/],
    ["a space", "abcde ghij", /CHECK constraint failed/],
    ["a non-ASCII letter", "abcdéfghij", /CHECK constraint failed/],
    ["a percent sign", "abcde%ghij", /CHECK constraint failed/],
  ] as const)("refuses %s", async (_, id, error) => {
    await expect(insertId(id)).rejects.toThrow(error);
  });

  it("accepts ten letters and digits", async () => {
    await expect(insertId(threadId())).resolves.toBeDefined();
  });
});

describe("threads: the shape CHECK", () => {
  it.each<[string, () => Shape]>([
    ["a site thread with a null path_key", () => ({ kind: "site", site: uniqueSite(), pathKey: null, urlHash: hash(), visibility: "public" })],
    ["a page thread with a null path_key", () => ({ kind: "page", site: uniqueSite(), pathKey: null, urlHash: hash(), visibility: "public" })],
    ["a site thread with a path", () => ({ kind: "site", site: uniqueSite(), pathKey: "/x", urlHash: hash(), visibility: "public" })],
    ["a page thread with an empty path_key", () => ({ kind: "page", site: uniqueSite(), pathKey: "", urlHash: hash(), visibility: "public" })],
    ["a page thread with no site", () => ({ kind: "page", site: null, pathKey: "/x", urlHash: hash(), visibility: "public" })],
    ["a page thread with no hash", () => ({ kind: "page", site: uniqueSite(), pathKey: "/x", urlHash: null, visibility: "public" })],
    ["a private page thread", () => ({ kind: "page", site: uniqueSite(), pathKey: "/x", urlHash: hash(), visibility: "private" })],
    ["a page key over 2048 bytes", () => ({ kind: "page", site: uniqueSite(), pathKey: `/${"é".repeat(1024)}`, urlHash: hash(), visibility: "public" })],
    ["a direct message with a site", () => ({ kind: "dm", site: uniqueSite(), pathKey: null, urlHash: null, visibility: "private" })],
    ["a direct message with a path_key", () => ({ kind: "dm", site: null, pathKey: "", urlHash: null, visibility: "private" })],
    ["a direct message with a hash", () => ({ kind: "dm", site: null, pathKey: null, urlHash: hash(), visibility: "private" })],
    ["a public direct message", () => ({ kind: "dm", site: null, pathKey: null, urlHash: null, visibility: "public" })],
    ["a listed direct message", () => ({ kind: "dm", site: null, pathKey: null, urlHash: null, visibility: "private", listed: 1 })],
    ["an unknown kind", () => ({ kind: "group", site: null, pathKey: null, urlHash: null, visibility: "private" })],
  ])("refuses %s", async (_, shape) => {
    await expect(insert(shape())).rejects.toThrow(/CHECK constraint failed/);
  });

  it.each<[string, () => Shape]>([
    ["a site thread", () => ({ kind: "site", site: uniqueSite(), pathKey: "", urlHash: hash(), visibility: "public" })],
    ["a page thread", () => ({ kind: "page", site: uniqueSite(), pathKey: "/a?b=c", urlHash: hash(), visibility: "public" })],
    ["a page key that keeps its host", () => ({ kind: "page", site: uniqueSite(), pathKey: "//docs.example.com/intro", urlHash: hash(), visibility: "public" })],
    ["a page key of exactly 2048 bytes", () => ({ kind: "page", site: uniqueSite(), pathKey: `/${"a".repeat(2047)}`, urlHash: hash(), visibility: "public" })],
    ["a direct message with null keys", () => ({ kind: "dm", site: null, pathKey: null, urlHash: null, visibility: "private" })],
  ])("accepts %s", async (_, shape) => {
    await expect(insert(shape())).resolves.toBeDefined();
  });
});

describe("GET /v1/s/{site}: query plans", () => {
  async function plan(sql: string, ...binds: unknown[]): Promise<string> {
    const { results } = await env.DB.prepare(`EXPLAIN QUERY PLAN ${sql}`).bind(...binds).all<{ detail: string }>();
    return results.map((r) => r.detail).join("\n");
  }

  it("the site thread comes from its partial index", async () => {
    const detail = await plan(SITE_SQL.siteThread, "example.com");
    expect(detail).toMatch(/SEARCH t USING INDEX threads_site_thread \(site=\?\)/);
    expect(detail).not.toMatch(/SCAN t/);
  });

  it("listed threads come from their partial index, already in order", async () => {
    const detail = await plan(SITE_SQL.listed, "example.com", 50);
    expect(detail).toMatch(/SEARCH t USING INDEX threads_site_listed \(site=\?\)/);
    expect(detail).not.toMatch(/TEMP B-TREE/);
  });

  it("page hashes come from a covering partial index, already in order", async () => {
    const detail = await plan(SITE_SQL.hashes, "example.com", 2000);
    expect(detail).toMatch(/SEARCH t USING COVERING INDEX threads_site_hashes \(site=\?\)/);
    expect(detail).not.toMatch(/TEMP B-TREE/);
  });

  it("a blocked site reads no thread: the block check runs once, before the threads", async () => {
    // SQLite runs the uncorrelated key subquery once (never "CORRELATED"); for a blocked site it
    // yields NULL, and the index search for NULL reads no thread.
    for (const [sql, ...binds] of [
      [SITE_SQL.siteThread, "example.com"],
      [SITE_SQL.listed, "example.com", 50],
      [SITE_SQL.hashes, "example.com", 2000],
    ] as const) {
      const detail = await plan(sql, ...binds);
      expect(detail).not.toMatch(/CORRELATED/);
    }
    const site = uniqueSite();
    await env.DB.prepare(`INSERT INTO blocked_sites (site, reason, created_at) VALUES (?1, 'owner', 1)`).bind(site).run();
    await env.DB.prepare(
      `WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500)
       INSERT INTO threads (id, kind, site, path_key, url_hash, visibility, listed, created_at, last_msg_at)
       SELECT printf('B%09d', i), 'page', ?1, '/p' || i, ?1 || '-' || i, 'public', 1, 1, i FROM n`,
    )
      .bind(site)
      .run();
    const result = await env.DB.prepare(SITE_SQL.hashes).bind(site, 2000).all();
    expect(result.results).toEqual([]);
    expect(result.meta.rows_read).toBeLessThan(5);
  });
});

describe("GET /v1/t/{id}: a denied thread reads no message", () => {
  async function rowsRead(id: string): Promise<{ rows: number; read: number }> {
    const result = await env.DB.prepare(HISTORY_SQL).bind(id, Number.MAX_SAFE_INTEGER, 51).all();
    return { rows: result.results.length, read: result.meta.rows_read };
  }

  it("a readable thread reads its page", async () => {
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, Array.from({ length: 60 }, () => ({})));
    const { rows, read } = await rowsRead(id);
    expect(rows).toBe(51);
    expect(read).toBeGreaterThanOrEqual(51);
  });

  it.each([
    ["removed", async () => addThread({ site: uniqueSite(), state: "removed" })],
    [
      "blocked",
      async () => {
        const site = uniqueSite();
        const id = await addThread({ site });
        await blockSite(site);
        return id;
      },
    ],
    [
      "private",
      async () => {
        const id = threadId();
        await env.DB.prepare(`INSERT INTO threads (id, kind, visibility, created_at, last_msg_at) VALUES (?1, 'dm', 'private', 1, 1)`).bind(id).run();
        return id;
      },
    ],
  ] as const)("a %s thread: no rows, almost nothing read", async (_, make) => {
    const id: string = await make();
    await addMessages(id, Array.from({ length: 60 }, () => ({})));
    const { rows, read } = await rowsRead(id);
    expect(rows).toBe(0);
    expect(read).toBeLessThan(5);
  });
});
