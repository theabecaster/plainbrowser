import { evictDurableObject, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { describe, expect, it } from "vitest";
import { FULL_RETRY_AFTER_S, REPLAY_LIMIT } from "../src/limits";
import { connectRequest, type SiteRoom } from "../src/room";
import type { Admission } from "../src/store";
import type { LiveFrame, Message } from "../src/types";
import { addDirectThread, addMessages, addThread, blockSite, get, threadId, uniqueSite } from "./fixtures";

interface Socket {
  ws: WebSocket;
  frames: LiveFrame[];
  /** Resolves once `count` frames in all have arrived. */
  until(count: number): Promise<LiveFrame[]>;
  closed: Promise<CloseEvent>;
}

function wrap(response: Response): Socket {
  expect(response.status).toBe(101);
  const ws = response.webSocket;
  if (!ws) throw new Error("no socket");
  const frames: LiveFrame[] = [];
  const waiters: { count: number; resolve: (f: LiveFrame[]) => void }[] = [];
  ws.addEventListener("message", (event) => {
    frames.push(JSON.parse(event.data as string) as LiveFrame);
    for (const w of [...waiters]) {
      if (frames.length >= w.count) {
        waiters.splice(waiters.indexOf(w), 1);
        w.resolve(frames.slice());
      }
    }
  });
  const closed = new Promise<CloseEvent>((resolve) => ws.addEventListener("close", resolve));
  ws.accept();
  const until = (count: number) =>
    new Promise<LiveFrame[]>((resolve, reject) => {
      if (frames.length >= count) return resolve(frames.slice());
      const timer = setTimeout(() => reject(new Error(`timed out at ${frames.length} of ${count} frames: ${JSON.stringify(frames)}`)), 4000);
      waiters.push({ count, resolve: (f) => (clearTimeout(timer), resolve(f)) });
    });
  return { ws, frames, until, closed };
}

function connect(thread: string, after = 0): Promise<Response> {
  return get(`/v1/t/${thread}/live?after=${after}`, { headers: { Upgrade: "websocket" } });
}

async function open(thread: string, after = 0): Promise<Socket> {
  return wrap(await connect(thread, after));
}

function room(site: string) {
  return env.ROOMS.get(env.ROOMS.idFromName(site));
}

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/** Runs the room's presence pass now (it is scheduled a moment after a connect or close). */
async function flush(site: string): Promise<void> {
  for (let i = 0; i < 20; i++) {
    if (await runDurableObjectAlarm(room(site))) return;
    await sleep(10);
  }
}

/** Waits until the room counts `count` sockets on the thread (a client close reaches it later). */
async function untilHere(site: string, thread: string, count: number): Promise<void> {
  for (let i = 0; i < 200; i++) {
    if ((await room(site).here(thread)) === count) return;
    await sleep(10);
  }
  throw new Error(`here never reached ${count}`);
}

/**
 * Holds the room's next admission read at a gate. `snapshot: "before"` reads D1 first and then
 * waits (the read saw the database as it was); `"after"` waits and then reads.
 */
async function gateNextLoad(site: string, snapshot: "before" | "after"): Promise<() => void> {
  let release!: () => void;
  const gate = new Promise<void>((resolve) => (release = resolve));
  await runInDurableObject(room(site), (instance: SiteRoom) => {
    const original = instance.load;
    let used = false;
    instance.load = async (thread: string, after: number): Promise<Admission> => {
      if (used) return original(thread, after);
      used = true;
      if (snapshot === "after") await gate;
      const result = await original(thread, after);
      if (snapshot === "before") await gate;
      return result;
    };
  });
  return release;
}

function message(seq: number, body = `message ${seq}`): Message {
  return { seq, author: null, body, createdAt: 1000 + seq, replyTo: null, deleted: false, hidden: false };
}

const seqsOf = (frames: LiveFrame[]) => frames.flatMap((f) => (f.type === "message" ? [f.message.seq] : []));

/** Lets queued frames arrive, to check that nothing more does. */
const settle = () => sleep(100);

describe("GET /v1/t/{id}/live", () => {
  it("sends the messages after `after`, then here", async () => {
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, [{ body: "one" }, { body: "two", replyTo: 1 }, { body: "three", deleted: true }]);
    const s = await open(id, 1);
    const frames = await s.until(3);
    expect(frames[0]).toEqual({
      type: "message",
      message: { seq: 2, author: null, body: "two", createdAt: 1002, replyTo: 1, deleted: false, hidden: false },
    });
    expect(frames[1]).toMatchObject({ type: "message", message: { seq: 3, deleted: true, body: null } });
    expect(frames[2]).toEqual({ type: "here", count: 1 });
    s.ws.close(1000);
  });

  it("with nothing new, only here", async () => {
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, [{}, {}]);
    const s = await open(id, 2);
    expect(await s.until(1)).toEqual([{ type: "here", count: 1 }]);
    await settle();
    expect(s.frames).toHaveLength(1);
    s.ws.close(1000);
  });

  it(`replays up to ${REPLAY_LIMIT} messages`, async () => {
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, Array.from({ length: REPLAY_LIMIT + 5 }, () => ({})));
    const s = await open(id, 5);
    const frames = await s.until(REPLAY_LIMIT + 1);
    expect(seqsOf(frames)).toEqual(Array.from({ length: REPLAY_LIMIT }, (_, i) => i + 6));
    expect(frames[REPLAY_LIMIT]).toEqual({ type: "here", count: 1 });
    s.ws.close(1000);
  });

  it(`more than ${REPLAY_LIMIT} missing: one resync, then live frames`, async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    await addMessages(id, Array.from({ length: REPLAY_LIMIT + 1 }, () => ({})));
    const s = await open(id, 0);
    expect(await s.until(2)).toEqual([{ type: "resync" }, { type: "here", count: 1 }]);
    await room(site).publish(id, { type: "message", message: message(REPLAY_LIMIT + 2) });
    expect((await s.until(3))[2]).toEqual({ type: "message", message: message(REPLAY_LIMIT + 2) });
    s.ws.close(1000);
  });

  it("presence: a new socket hears its count at once, the others after one coalesced pass", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const other = await addThread({ site });
    const a = await open(id);
    expect(await a.until(1)).toEqual([{ type: "here", count: 1 }]);
    const b = await open(id);
    expect(await b.until(1)).toEqual([{ type: "here", count: 2 }]);
    const c = await open(other);
    expect(await c.until(1)).toEqual([{ type: "here", count: 1 }]);

    await flush(site);
    expect((await a.until(2))[1]).toEqual({ type: "here", count: 2 });
    await settle();
    expect(b.frames).toHaveLength(1); // its count did not change
    expect(c.frames).toHaveLength(1); // another thread's count is its own

    b.ws.close(1000);
    await untilHere(site, id, 1);
    await flush(site);
    expect((await a.until(3))[2]).toEqual({ type: "here", count: 1 });
    await settle();
    expect(c.frames).toHaveLength(1);
    a.ws.close(1000);
    c.ws.close(1000);
  });

  it("a burst of connections costs each existing socket one presence frame, not one per arrival", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const first = await open(id);
    await first.until(1);
    const rest: Socket[] = [];
    for (let i = 0; i < 15; i++) rest.push(await open(id));
    await flush(site);
    expect((await first.until(2))[1]).toEqual({ type: "here", count: 16 });
    await settle();
    expect(first.frames).toHaveLength(2);
    // Each later socket heard its own count on arrival and, once, the final count.
    for (const [i, s] of rest.entries()) {
      expect(s.frames[0]).toEqual({ type: "here", count: i + 2 });
      expect(s.frames.length).toBe(i + 2 === 16 ? 1 : 2);
    }
    for (const s of [first, ...rest]) s.ws.close(1000);
  });

  it("is held by the room named by the thread's site", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const s = await open(id);
    await s.until(1);
    expect(await room(site).here(id)).toBe(1);
    expect(await room(uniqueSite()).here(id)).toBe(0);
    s.ws.close(1000);
  });

  it("publish sends the write path's frames to that thread's sockets only", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const other = await addThread({ site });
    await addMessages(id, [{}]);
    const s = await open(id, 0);
    const o = await open(other, 0);
    await s.until(2);
    await o.until(1);

    await room(site).publish(id, { type: "message", message: message(2) });
    await room(site).publish(id, { type: "deleted", seq: 1 });
    await room(site).publish(id, { type: "hidden", seq: 2, hidden: true });
    await room(site).publish(id, { type: "state", state: "locked" });
    const frames = await s.until(6);
    expect(frames.slice(2)).toEqual([
      { type: "message", message: message(2) },
      { type: "deleted", seq: 1 },
      { type: "hidden", seq: 2, hidden: true },
      { type: "state", state: "locked" },
    ]);
    await settle();
    expect(o.frames.filter((f) => f.type !== "here")).toEqual([]);
    s.ws.close(1000);
    o.ws.close(1000);
  });

  it("does not resend a message the replay already sent", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    await addMessages(id, [{}, {}]);
    const s = await open(id, 0);
    await s.until(3);
    await room(site).publish(id, { type: "message", message: message(2) });
    await room(site).publish(id, { type: "message", message: message(3) });
    expect(seqsOf(await s.until(4))).toEqual([1, 2, 3]);
    await settle();
    expect(s.frames).toHaveLength(4);
    s.ws.close(1000);
  });

  describe("the handoff from replay to live", () => {
    // The review's interleaving: A's admission is held, message 2 is posted and published, then
    // B connects. Nobody may see a live frame before their replay, or a message twice.
    it.each(["before", "after"] as const)("A's read %s the post: both get 1, 2 once, in order", async (snapshot) => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await addMessages(id, [{}]);
      const release = await gateNextLoad(site, snapshot);
      const aResponse = connect(id, 0);
      await sleep(50); // A is pending in the room

      await addMessages(id, [{}]); // the write path commits message 2...
      await room(site).publish(id, { type: "message", message: message(2) }); // ...then publishes it

      const b = await open(id, 0);
      const bFrames = await b.until(3);
      expect(seqsOf(bFrames)).toEqual([1, 2]);
      expect(bFrames[2]).toEqual({ type: "here", count: 1 });

      release();
      const a = wrap(await aResponse);
      const aFrames = await a.until(3);
      expect(seqsOf(aFrames)).toEqual([1, 2]);
      expect(aFrames[2]).toEqual({ type: "here", count: 2 });
      await settle();
      expect(a.frames.filter((f) => f.type === "message")).toHaveLength(2);
      expect(b.frames.filter((f) => f.type === "message")).toHaveLength(2);
      a.ws.close(1000);
      b.ws.close(1000);
    });

    it("frames other than messages published during the read arrive after the replay, in order", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await addMessages(id, [{}]);
      const release = await gateNextLoad(site, "before");
      const aResponse = connect(id, 0);
      await sleep(50);
      await room(site).publish(id, { type: "hidden", seq: 1, hidden: true });
      await room(site).publish(id, { type: "state", state: "locked" });
      release();
      const a = wrap(await aResponse);
      expect(await a.until(4)).toEqual([
        { type: "message", message: message(1) },
        { type: "hidden", seq: 1, hidden: true },
        { type: "state", state: "locked" },
        { type: "here", count: 1 },
      ]);
      a.ws.close(1000);
    });
  });

  describe("moderation and admission", () => {
    it("a thread removed while a connection is being admitted: 410, no history", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await addMessages(id, [{ body: "secret" }]);
      const release = await gateNextLoad(site, "before");
      const pending = connect(id, 0);
      await sleep(50);
      await env.DB.prepare(`UPDATE threads SET state = 'removed' WHERE id = ?1`).bind(id).run();
      await room(site).closeThread(id);
      release();
      const response = await pending;
      expect(response.status).toBe(410);
      expect(response.webSocket).toBeNull();
      expect(await response.json()).toEqual({ error: { code: "removed" } });
      expect(await room(site).here(id)).toBe(0);
    });

    it("a site blocked while a connection is being admitted: 403", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const release = await gateNextLoad(site, "before");
      const pending = connect(id, 0);
      await sleep(50);
      await blockSite(site);
      await room(site).closeSite();
      release();
      const response = await pending;
      expect(response.status).toBe(403);
      expect(await response.json()).toEqual({ error: { code: "blocked_site" } });
    });

    it("the room re-reads access: removed after the Worker's check is refused", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await env.DB.prepare(`UPDATE threads SET state = 'removed' WHERE id = ?1`).bind(id).run();
      const response = await room(site).fetch(connectRequest(id, 0));
      expect(response.status).toBe(410);
      await blockSite(site);
      expect((await room(site).fetch(connectRequest(id, 0))).status).toBe(403);
    });

    it("closeThread sends removed and closes that thread's sockets only, also after eviction", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const other = await addThread({ site });
      const s = await open(id);
      const o = await open(other);
      await s.until(1);
      await o.until(1);
      await evictDurableObject(room(site));
      await room(site).closeThread(id);
      expect((await s.until(2))[1]).toEqual({ type: "state", state: "removed" });
      expect((await s.closed).code).toBe(1000);
      expect(o.ws.readyState).toBe(WebSocket.OPEN);
      o.ws.close(1000);
    });

    it("publishing a removed state closes the sockets the same way", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const s = await open(id);
      await s.until(1);
      await room(site).publish(id, { type: "state", state: "removed" });
      expect((await s.until(2))[1]).toEqual({ type: "state", state: "removed" });
      expect((await s.closed).code).toBe(1000);
    });

    it("closeSite closes every socket in the room, also after eviction", async () => {
      const site = uniqueSite();
      const a = await open(await addThread({ site }));
      const b = await open(await addThread({ site }));
      await a.until(1);
      await b.until(1);
      await evictDurableObject(room(site));
      await blockSite(site);
      await room(site).closeSite();
      expect((await a.closed).code).toBe(1000);
      expect((await b.closed).code).toBe(1000);
    });
  });

  describe("limits", () => {
    async function setLimits(site: string, thread: number, all: number): Promise<void> {
      await runInDurableObject(room(site), (instance: SiteRoom) => {
        instance.limits = { thread, site: all };
      });
    }

    async function expectFull(response: Response): Promise<void> {
      expect(response.status).toBe(429);
      expect(response.headers.get("Retry-After")).toBe(String(FULL_RETRY_AFTER_S));
      expect(response.headers.get("Cache-Control")).toBe("no-store");
      expect(await response.json()).toEqual({ error: { code: "rate_limited" } });
    }

    it("refuses past the thread and site limits, and recovers after a close and an eviction", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const other = await addThread({ site });
      await setLimits(site, 2, 3);
      const a = await open(id);
      const b = await open(id);
      await expectFull(await connect(id)); // the thread is full
      const c = await open(other);
      await expectFull(await connect(other)); // the site is full

      b.ws.close(1000);
      await untilHere(site, id, 1);
      const d = await open(id);
      await d.until(1);

      await evictDurableObject(room(site));
      await setLimits(site, 2, 3); // the field resets; the counts come from the runtime
      await expectFull(await connect(id));
      await expectFull(await connect(other));
      for (const s of [a, c, d]) s.ws.close(1000);
    });

    it("counts a connection still being admitted", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await setLimits(site, 1, 10);
      const release = await gateNextLoad(site, "before");
      const pending = connect(id);
      await sleep(50);
      await expectFull(await connect(id));
      release();
      const s = wrap(await pending);
      await s.until(1);
      s.ws.close(1000);
    });
  });

  describe("failures", () => {
    it("a failed admission read answers 500 internal and accepts nothing", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await runInDurableObject(room(site), (instance: SiteRoom) => {
        instance.load = async () => {
          throw new Error("D1 is down");
        };
      });
      const response = await connect(id);
      expect(response.status).toBe(500);
      expect(response.headers.get("Cache-Control")).toBe("no-store");
      expect(await response.json()).toEqual({ error: { code: "internal" } });
      expect(await room(site).here(id)).toBe(0);
    });

    it("a socket error: the count recovers and the others hear it", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const a = await open(id);
      const b = await open(id);
      await a.until(1);
      await b.until(1);
      await flush(site);
      await a.until(2);
      await runInDurableObject(room(site), async (instance: SiteRoom, state) => {
        const ws = state.getWebSockets(id)[0];
        if (!ws) throw new Error("no socket");
        ws.close(1011, "error");
        await instance.webSocketError(ws, new Error("reset"));
      });
      const gone = await Promise.race([a.closed.then(() => a), b.closed.then(() => b)]);
      const survivor = gone === a ? b : a;
      await untilHere(site, id, 1);
      await flush(site);
      for (let i = 0; i < 100 && JSON.stringify(survivor.frames.at(-1)) !== JSON.stringify({ type: "here", count: 1 }); i++) await sleep(10);
      expect(survivor.frames.at(-1)).toEqual({ type: "here", count: 1 });
      survivor.ws.close(1000);
    });

    it("an application frame closes the socket (1008)", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const s = await open(id);
      await s.until(1);
      s.ws.send(JSON.stringify({ type: "message", body: "hi" }));
      expect((await s.closed).code).toBe(1008);
      await untilHere(site, id, 0);
    });

    it("a binary frame closes the socket too", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const s = await open(id);
      await s.until(1);
      s.ws.send(new Uint8Array([1, 2, 3]));
      expect((await s.closed).code).toBe(1008);
    });
  });

  describe("after hibernation", () => {
    it("counts, replays and publishes from the runtime's sockets, not memory", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await addMessages(id, [{}]);
      const a = await open(id, 0);
      await a.until(2);

      await evictDurableObject(room(site));

      // A new socket after the eviction sees the old one in the count...
      const b = await open(id, 1);
      expect(await b.until(1)).toEqual([{ type: "here", count: 2 }]);
      await flush(site);
      expect((await a.until(3))[2]).toEqual({ type: "here", count: 2 });
      expect(await room(site).here(id)).toBe(2);

      await evictDurableObject(room(site));

      // ...the replay mark survives in the attachment (seq 1 is not resent to `a`)...
      await room(site).publish(id, { type: "message", message: message(1) });
      await room(site).publish(id, { type: "message", message: message(2) });
      expect(seqsOf(await a.until(4))).toEqual([1, 2]);
      expect(seqsOf(await b.until(2))).toEqual([2]);

      await evictDurableObject(room(site));

      // ...and a close after eviction still tells the rest.
      b.ws.close(1000);
      await untilHere(site, id, 1);
      await flush(site);
      expect((await a.until(5))[4]).toEqual({ type: "here", count: 1 });
      a.ws.close(1000);
    });
  });

  describe("refusals", () => {
    it("without an Upgrade header: 426", async () => {
      const id = await addThread({ site: uniqueSite() });
      const response = await get(`/v1/t/${id}/live?after=0`);
      expect(response.status).toBe(426);
      expect(response.headers.get("Upgrade")).toBe("websocket");
      expect(await response.json()).toEqual({ error: { code: "bad_request" } });
    });

    it.each(["", "?after=", "?after=-1", "?after=x", "?after=1.5"])("a bad after (%s): 400", async (query) => {
      const id = await addThread({ site: uniqueSite() });
      const response = await get(`/v1/t/${id}/live${query}`, { headers: { Upgrade: "websocket" } });
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual({ error: { code: "bad_request" } });
    });

    it.each([
      ["unknown", async (): Promise<string> => threadId(), 404, "not_found"],
      ["malformed", async (): Promise<string> => "bad-id", 404, "not_found"],
      ["direct message", addDirectThread, 404, "not_found"],
      ["removed", async (): Promise<string> => addThread({ site: uniqueSite(), state: "removed" }), 410, "removed"],
      [
        "blocked site",
        async (): Promise<string> => {
          const site = uniqueSite();
          const id = await addThread({ site });
          await blockSite(site);
          return id;
        },
        403,
        "blocked_site",
      ],
    ] as const)("a %s thread: %i", async (_, make, status, code) => {
      const id = await make();
      const response = await connect(id);
      expect(response.status).toBe(status);
      expect(await response.json()).toEqual({ error: { code } });
    });
  });
});
