import { env } from "cloudflare:workers";
import { describe, expect, it } from "vitest";
import { EXPIRES } from "../src/sitecache";
import { addDirectThread, addThread, blockSite, get, getJson, uniqueSite, urlHash } from "./fixtures";

describe("GET /v1/s/{site}", () => {
  it("answers 200 with nulls and empty lists for a site with nothing", async () => {
    const site = uniqueSite();
    const { status, body, response } = await getJson(`/v1/s/${site}`);
    expect(status).toBe(200);
    expect(body).toEqual({ site, state: "open", siteThread: null, threads: [], pageHashes: [] });
    expect(response.headers.get("Cache-Control")).toMatch(/^public, max-age=(59|60)$/);
    expect(response.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
  });

  it("returns the site thread, listed page threads newest first, and every page hash not removed", async () => {
    const site = uniqueSite();
    const siteThread = await addThread({ site, kind: "site", title: "Whole site", lastMsgAt: 5000 });
    const older = await addThread({ site, pathKey: "/older", listed: true, title: "Older", lastMsgAt: 2000 });
    const newer = await addThread({ site, pathKey: "/newer", listed: true, title: "Newer", lastMsgAt: 3000, displayUrl: `https://${site}/newer` });
    const unlisted = await addThread({ site, pathKey: "/quiet", listed: false, lastMsgAt: 1000 });
    const locked = await addThread({ site, pathKey: "/locked", listed: true, state: "locked", lastMsgAt: 1500 });
    await addThread({ site, pathKey: "/gone", listed: true, state: "removed", lastMsgAt: 9000 });
    await addThread({ site: uniqueSite(), pathKey: "/elsewhere", listed: true });
    await addDirectThread();

    const { body } = await getJson(`/v1/s/${site}`);
    expect(body.state).toBe("open");
    expect(body.siteThread).toEqual({
      id: siteThread,
      kind: "site",
      site,
      title: "Whole site",
      displayUrl: null,
      lastMessageAt: 5000,
      messageCount: 0,
      posterCount: 0,
    });
    expect(body.threads.map((t: { id: string }) => t.id)).toEqual([newer, older, locked]);
    expect(body.threads[0]).toEqual({
      id: newer,
      kind: "page",
      site,
      title: "Newer",
      displayUrl: `https://${site}/newer`,
      lastMessageAt: 3000,
      messageCount: 0,
      posterCount: 0,
    });
    // Page threads that are not removed (live or locked), newest activity first; not the site thread.
    expect(body.pageHashes).toEqual([
      { h: await urlHash(site, "/newer"), id: newer },
      { h: await urlHash(site, "/older"), id: older },
      { h: await urlHash(site, "/locked"), id: locked },
      { h: await urlHash(site, "/quiet"), id: unlisted },
    ]);
  });

  it("lists at most 50 page threads", async () => {
    const site = uniqueSite();
    for (let i = 0; i < 52; i++) await addThread({ site, listed: true, lastMsgAt: 1000 + i });
    const { body } = await getJson(`/v1/s/${site}`);
    expect(body.threads).toHaveLength(50);
    expect(body.threads[0].lastMessageAt).toBe(1051);
    expect(body.threads[49].lastMessageAt).toBe(1002);
    expect(body.pageHashes).toHaveLength(52);
  });

  it("leaves out a removed site thread", async () => {
    const site = uniqueSite();
    await addThread({ site, kind: "site", state: "removed" });
    const { body } = await getJson(`/v1/s/${site}`);
    expect(body.siteThread).toBeNull();
  });

  it("answers blocked with everything else empty", async () => {
    const site = uniqueSite();
    await addThread({ site, kind: "site" });
    await addThread({ site, listed: true });
    await blockSite(site);
    const { status, body } = await getJson(`/v1/s/${site}`);
    expect(status).toBe(200);
    expect(body).toEqual({ site, state: "blocked", siteThread: null, threads: [], pageHashes: [] });
  });

  it("blocks a path-based site through its host", async () => {
    const host = uniqueSite();
    const site = `${host}/owner/repo`;
    await addThread({ site, listed: true });
    await blockSite(host);
    const { body } = await getJson(`/v1/s/${encodeURIComponent(site)}`);
    expect(body.state).toBe("blocked");
    expect(body.threads).toEqual([]);
  });

  it("takes a path-based site percent-encoded as one segment", async () => {
    const site = `${uniqueSite()}/owner/repo`;
    const id = await addThread({ site, listed: true });
    const { status, body } = await getJson(`/v1/s/${encodeURIComponent(site)}`);
    expect(status).toBe(200);
    expect(body.site).toBe(site);
    expect(body.threads.map((t: { id: string }) => t.id)).toEqual([id]);
    // Unencoded, the slashes make it another route.
    expect((await get(`/v1/s/${site}`)).status).toBe(404);
  });

  it.each(["Example.com", ".example.com", "example.com.", "%E0%A4%A", "%3Cscript%3E", "example.com%2F..", "a%00b", "%20"])(
    "refuses %s with 400 bad_request",
    async (segment) => {
      const { status, body, response } = await getJson(`/v1/s/${segment}`);
      expect(status).toBe(400);
      expect(body).toEqual({ error: { code: "bad_request" } });
      expect(response.headers.get("Cache-Control")).toBe("no-store");
    },
  );
});

describe("GET /v1/s/{site}: pageHashes cap and opaque page keys", () => {
  it("caps pageHashes at the 2000 with the newest activity", async () => {
    const site = uniqueSite();
    await env.DB.prepare(
      `WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2005)
       INSERT INTO threads (id, kind, site, path_key, url_hash, visibility, state, created_at, last_msg_at)
       SELECT printf('C%09d', i), 'page', ?1, '/p' || i, ?1 || '-' || i, 'public', 'live', 1, i FROM n`,
    )
      .bind(site)
      .run();
    const response = await get(`/v1/s/${site}`);
    const text = await response.text();
    const body = JSON.parse(text);
    expect(body.pageHashes).toHaveLength(2000);
    // The size budget at the cap, with real 64-character hashes: under 200 KB before compression (about 90 bytes each).
    const fullSize = text.length + 2000 * (64 - `${site}-2005`.length);
    expect(fullSize).toBeLessThan(200_000);
    expect(body.pageHashes[0].id).toBe("C000002005");
    expect(body.pageHashes[1999].id).toBe("C000000006");
  });

  it("a page key that keeps its host (`//docs.example.com/intro`) is stored and hashed as given", async () => {
    const site = uniqueSite();
    const id = await addThread({ site, pathKey: `//docs.${site}/intro` });
    const { body } = await getJson(`/v1/s/${site}`);
    expect(body.pageHashes).toEqual([{ h: await urlHash(site, `//docs.${site}/intro`), id }]);
  });
});

describe("GET /v1/s/{site}: the server's cache, end to end", () => {
  it("a repeat within the minute is served from cache, without D1", async () => {
    const site = uniqueSite();
    const first = await get(`/v1/s/${site}`);
    expect(((await first.json()) as { threads: unknown[] }).threads).toEqual([]);
    await addThread({ site, listed: true });
    const again = await get(`/v1/s/${site}`);
    expect(((await again.json()) as { threads: unknown[] }).threads).toEqual([]); // not read yet
    expect(first.headers.get("Cache-Control")).toMatch(/^public, max-age=(59|60)$/);
    expect(again.headers.get("Cache-Control")).toMatch(/^public, max-age=(5\d|60)$/);
    expect(again.headers.get(EXPIRES)).toBeNull();
    expect(first.headers.get(EXPIRES)).toBeNull();
  });

  it("an expired copy is replaced by fresh state from D1", async () => {
    const site = uniqueSite();
    const id = await addThread({ site, listed: true });
    await blockSite(site);
    await caches.default.put(
      new Request(`https://chat.test/v1/s/${site}`),
      new Response(JSON.stringify({ site, state: "open", siteThread: null, threads: [{ id }], pageHashes: [] }), {
        headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "public, max-age=60", [EXPIRES]: String(Date.now() - 1) },
      }),
    );
    const response = await get(`/v1/s/${site}`);
    expect(await response.json()).toEqual({ site, state: "blocked", siteThread: null, threads: [], pageHashes: [] });
    const refilled = await caches.default.match(new Request(`https://chat.test/v1/s/${site}`));
    expect(Number(refilled?.headers.get(EXPIRES))).toBeGreaterThan(Date.now());
    await refilled?.arrayBuffer();
  });

  it("errors are not cached", async () => {
    const response = await get(`/v1/s/BAD`);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
    expect(await caches.default.match(new Request(`https://chat.test/v1/s/BAD`))).toBeUndefined();
    await response.arrayBuffer();
  });

  it("the cache key is the canonical site, not the spelling of the request", async () => {
    const site = `${uniqueSite()}/owner/repo`;
    await get(`/v1/s/${encodeURIComponent(site)}`).then((r) => r.arrayBuffer());
    await addThread({ site, listed: true });
    const response = await get(`/v1/s/${encodeURIComponent(site).replaceAll("%2F", "%2f")}`);
    expect(((await response.json()) as { threads: unknown[] }).threads).toEqual([]);
  });
});
