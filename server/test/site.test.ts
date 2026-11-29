import { describe, expect, it } from "vitest";
import { addDirectThread, addThread, blockSite, get, getJson, uniqueSite, urlHash } from "./fixtures";

describe("GET /v1/s/{site}", () => {
  it("answers 200 with nulls and empty lists for a site with nothing", async () => {
    const site = uniqueSite();
    const { status, body, response } = await getJson(`/v1/s/${site}`);
    expect(status).toBe(200);
    expect(body).toEqual({ site, state: "open", siteThread: null, threads: [], pageHashes: [] });
    expect(response.headers.get("Cache-Control")).toBe("public, max-age=60");
    expect(response.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
  });

  it("returns the site thread, listed page threads newest first, and every live page's hash", async () => {
    const site = uniqueSite();
    const siteThread = await addThread({ site, kind: "site", title: "Whole site", lastMsgAt: 5000 });
    const older = await addThread({ site, pathKey: "/older", listed: true, title: "Older", lastMsgAt: 2000 });
    const newer = await addThread({ site, pathKey: "/newer", listed: true, title: "Newer", lastMsgAt: 3000, displayUrl: `https://${site}/newer` });
    const unlisted = await addThread({ site, pathKey: "/quiet", listed: false });
    const locked = await addThread({ site, pathKey: "/locked", listed: true, state: "locked", lastMsgAt: 1500 });
    const removed = await addThread({ site, pathKey: "/gone", listed: true, state: "removed", lastMsgAt: 9000 });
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
    // Only live page threads: not the site thread, not locked or removed ones.
    const hashes = new Map(body.pageHashes.map((p: { h: string; id: string }) => [p.id, p.h]));
    expect([...hashes.keys()].sort()).toEqual([older, newer, unlisted].sort());
    expect(hashes.get(unlisted)).toBe(await urlHash(site, "/quiet"));
    expect(removed).not.toBeUndefined();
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
