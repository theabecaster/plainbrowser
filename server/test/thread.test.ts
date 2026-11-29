import { describe, expect, it } from "vitest";
import { addDirectThread, addMessages, addThread, addUser, blockSite, getJson, threadId, uniqueSite } from "./fixtures";

async function threadWith(count: number): Promise<string> {
  const id = await addThread({ site: uniqueSite(), listed: true, title: "T" });
  await addMessages(id, Array.from({ length: count }, () => ({})));
  return id;
}

const seqs = (body: { messages: { seq: number }[] }) => body.messages.map((m) => m.seq);

describe("GET /v1/t/{id}", () => {
  it("returns the thread, its messages ascending, hasMore and here", async () => {
    const site = uniqueSite();
    const author = await addUser("ada");
    const id = await addThread({ site, pathKey: "/p", listed: true, title: "A page", displayUrl: `https://${site}/p`, posterCount: 1 });
    await addMessages(id, [{ body: "first", authorId: author }, { body: "reply", authorId: author, replyTo: 1 }]);

    const { status, body, response } = await getJson(`/v1/t/${id}`);
    expect(status).toBe(200);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
    expect(body).toEqual({
      thread: {
        id,
        kind: "page",
        site,
        title: "A page",
        displayUrl: `https://${site}/p`,
        lastMessageAt: 1002,
        messageCount: 2,
        posterCount: 1,
        state: "live",
        listed: true,
        createdAt: 1000,
      },
      messages: [
        { seq: 1, author: { id: author, handle: "ada" }, body: "first", createdAt: 1001, replyTo: null, deleted: false, hidden: false },
        { seq: 2, author: { id: author, handle: "ada" }, body: "reply", createdAt: 1002, replyTo: 1, deleted: false, hidden: false },
      ],
      hasMore: false,
      here: 0,
    });
  });

  it("shows deleted, hidden and orphaned messages per the contract", async () => {
    const author = await addUser();
    const gone = await addUser(undefined, 5000);
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, [
      { body: "secret", authorId: author, deleted: true },
      { body: "reported", authorId: author, hidden: true },
      { body: "orphan", authorId: gone },
      { body: "nobody", authorId: null },
    ]);
    const { body } = await getJson(`/v1/t/${id}`);
    const [deleted, hidden, orphan, nobody] = body.messages;
    expect(deleted).toMatchObject({ seq: 1, deleted: true, body: null, author: null });
    expect(hidden).toMatchObject({ seq: 2, hidden: true, body: "reported", author: { id: author } });
    expect(orphan).toMatchObject({ seq: 3, author: null, body: "orphan" });
    expect(nobody).toMatchObject({ seq: 4, author: null, body: "nobody" });
  });

  it("serves a locked thread", async () => {
    const id = await addThread({ site: uniqueSite(), state: "locked" });
    const { status, body } = await getJson(`/v1/t/${id}`);
    expect(status).toBe(200);
    expect(body.thread.state).toBe("locked");
  });

  describe("paging", () => {
    it("without before: the newest 50, ascending", async () => {
      const id = await threadWith(120);
      const { body } = await getJson(`/v1/t/${id}`);
      expect(seqs(body)).toEqual(Array.from({ length: 50 }, (_, i) => 71 + i));
      expect(body.hasMore).toBe(true);
    });

    it("with before: the limit messages just under it", async () => {
      const id = await threadWith(120);
      const { body } = await getJson(`/v1/t/${id}?before=71&limit=20`);
      expect(seqs(body)).toEqual(Array.from({ length: 20 }, (_, i) => 51 + i));
      expect(body.hasMore).toBe(true);
    });

    it("the last page reaches seq 1 with hasMore false", async () => {
      const id = await threadWith(120);
      const { body } = await getJson(`/v1/t/${id}?before=21&limit=20`);
      expect(seqs(body)).toEqual(Array.from({ length: 20 }, (_, i) => 1 + i));
      expect(body.hasMore).toBe(false);
    });

    it("a short last page", async () => {
      const id = await threadWith(10);
      const { body } = await getJson(`/v1/t/${id}?before=4&limit=5`);
      expect(seqs(body)).toEqual([1, 2, 3]);
      expect(body.hasMore).toBe(false);
    });

    it("exactly limit messages left: hasMore false", async () => {
      const id = await threadWith(5);
      const { body } = await getJson(`/v1/t/${id}?limit=5`);
      expect(seqs(body)).toEqual([1, 2, 3, 4, 5]);
      expect(body.hasMore).toBe(false);
    });

    it("before=1 is empty", async () => {
      const id = await threadWith(3);
      const { body } = await getJson(`/v1/t/${id}?before=1`);
      expect(body.messages).toEqual([]);
      expect(body.hasMore).toBe(false);
    });

    it("before past the end is the newest page", async () => {
      const id = await threadWith(3);
      const { body } = await getJson(`/v1/t/${id}?before=999`);
      expect(seqs(body)).toEqual([1, 2, 3]);
    });

    it("limit=1", async () => {
      const id = await threadWith(3);
      const { body } = await getJson(`/v1/t/${id}?limit=1`);
      expect(seqs(body)).toEqual([3]);
      expect(body.hasMore).toBe(true);
    });

    it("a limit above 50 is served as 50", async () => {
      const id = await threadWith(60);
      const { status, body } = await getJson(`/v1/t/${id}?limit=500`);
      expect(status).toBe(200);
      expect(body.messages).toHaveLength(50);
    });

    it("a thread with no messages", async () => {
      const id = await threadWith(0);
      const { body } = await getJson(`/v1/t/${id}`);
      expect(body.messages).toEqual([]);
      expect(body.hasMore).toBe(false);
    });

    it.each(["before=0", "before=-1", "before=abc", "before=1.5", "before=", "limit=0", "limit=-5", "limit=x", "limit=1e2"])(
      "refuses %s with 400",
      async (query) => {
        const id = await threadWith(1);
        const { status, body } = await getJson(`/v1/t/${id}?${query}`);
        expect(status).toBe(400);
        expect(body).toEqual({ error: { code: "bad_request" } });
      },
    );
  });

  it("an unknown id is 404 not_found", async () => {
    const { status, body } = await getJson(`/v1/t/${threadId()}`);
    expect(status).toBe(404);
    expect(body).toEqual({ error: { code: "not_found" } });
  });

  it.each(["short", "waytoolong12", "abc%20defgh", "abc-defghi"])("a malformed id (%s) is 404", async (id) => {
    expect((await getJson(`/v1/t/${id}`)).status).toBe(404);
  });

  it("a removed thread is 410 removed", async () => {
    const id = await addThread({ site: uniqueSite(), state: "removed" });
    const { status, body } = await getJson(`/v1/t/${id}`);
    expect(status).toBe(410);
    expect(body).toEqual({ error: { code: "removed" } });
  });

  it("a direct message thread is 404: no membership auth yet", async () => {
    const id = await addDirectThread();
    await addMessages(id, [{ body: "private" }]);
    const { status, body } = await getJson(`/v1/t/${id}`);
    expect(status).toBe(404);
    expect(JSON.stringify(body)).not.toContain("private");
  });

  it("a thread on a blocked site is 403 blocked_site", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    await blockSite(site);
    const { status, body } = await getJson(`/v1/t/${id}`);
    expect(status).toBe(403);
    expect(body).toEqual({ error: { code: "blocked_site" } });
  });
});
